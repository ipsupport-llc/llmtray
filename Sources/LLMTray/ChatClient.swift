import AppKit
import Combine
import Foundation
import LLMTrayCore

@MainActor
final class ChatClient: ObservableObject {
    /// Stable for this client's lifetime: its tab's identity.
    let tabID = UUID()
    @Published var messages: [ChatMessage] = [] {
        didSet { hasUnsavedChanges = true }
    }
    /// The answer waits for a model being loaded (shown as such).
    @Published private(set) var isWaitingForModelLoad = false
    /// The message waits for the chat model's download (first run).
    @Published private(set) var isWaitingForModelDownload = false
    /// A message to bring into view and mark for a moment: a chat opened
    /// from a search result, at the message the words are in.
    struct RevealRequest: Equatable {
        let messageID: UUID
        let id = UUID()
    }
    @Published var revealRequest: RevealRequest?

    /// Brings the first message with `query`'s words into view, among the
    /// ones the chat shows (and saves: what the search looked through).
    func reveal(matching query: String) {
        let shown = messages.filter { $0.role != "tool" && !$0.isToolContext }
        guard let i = ChatSearchText.firstMessage(matching: query, in: shown.map(\.content)) else { return }
        revealRequest = RevealRequest(messageID: shown[i].id)
    }
    /// What the sent request waits behind, before its answer starts: the
    /// model answers one request at a time (shown as such).
    enum WaitingBehind { case anotherChat, anotherRequest }
    @Published private(set) var waitingBehind: WaitingBehind?
    /// The current request's response has started (or it ended), and which
    /// request is current (a tool round sends the next one).
    private var answerStarted = false
    private var streamNumber = 0
    @Published var isStreaming: Bool = false {
        // A stream's end: the rest of a spoken answer is read (adr/0016).
        didSet { if oldValue, !isStreaming { SpokenAnswers.shared.streamEnded(client: ObjectIdentifier(self)) } }
    }
    @Published var lastTokensPerSecond: Double?
    /// A voice conversation runs in this chat (adr/0031): requests carry
    /// the voice-mode prompt.
    var voiceMode = false
    @Published var errorText: String?
    // True while a generate_image tool call is actually running (mflux
    // bootstrap + generation) -- distinct from isStreaming since this
    // spans the gap between the tool-call-carrying response finishing and
    // the follow-up request (with the tool's result) starting. isBusy
    // covers both for UI gating.
    @Published private(set) var isGeneratingMedia: Bool = false
    /// A tool round is running (any tool, not only image generation): the
    /// turn is still in progress -- no second message may interleave.
    @Published private(set) var isRunningTools: Bool = false
    @Published private(set) var mfluxStatusText: String = ""
    // Mirrored from MfluxManager (see its stepProgress/previewImage docs)
    // for the same reason mfluxStatusText is -- ContentView only imports
    // this file's types, not MfluxManager's directly.
    @Published private(set) var mfluxStepProgress: (step: Int, total: Int)?
    @Published private(set) var mfluxPreviewImage: NSImage?
    /// Mirrored from MusicManager, like the mflux ones.
    @Published private(set) var musicStatusText: String = ""
    @Published private(set) var musicProgress: Int?
    enum MediaKind { case image, music }
    /// What a generated image's or song's buttons do.
    enum MediaAction { case regenerate, tweak, remove }
    /// Creator mode's draft on screen, waiting for the user or its countdown.
    @Published var draft: GenerationDraft?
    /// A folder grant prompt on screen (adr/0014): a folder tool's call
    /// waits for it, or the user opened it (Allow Folder…).
    @Published var folderPrompt: FolderAccessPrompt?
    /// An MCP call waiting for the user (adr/0027).
    @Published var mcpPrompt: MCPCallPrompt?
    /// "Allow for This Chat": approval key → the definition hash it was
    /// given for, per server; ends with the chat on screen.
    private var mcpChatAllowances: [UUID: [String: String]] = [:]
    /// The chat's pending folder plan, or the last one's result.
    @Published var folderPlan: FolderPlanModel?
    /// The chat as the folder grants know it, per visit: a saved chat's
    /// session id plus the visit's, a temporary chat's own. Never reused, so
    /// a call that outlived a visit can't write for the next one; its grants
    /// and plan end with the visit.
    private(set) var folderChatID = UUID().uuidString

    static func folderChatID(_ session: UUID?) -> String {
        let visit = UUID().uuidString
        return session.map { "\($0.uuidString)#\(visit)" } ?? visit
    }
    /// Waiting in the app-wide generator queue: how many are ahead (the
    /// running one included); nil once it runs.
    @Published private(set) var mediaQueuePosition: Int?
    /// Waiting for a model download of the generator this needs (a
    /// Settings or setup download holds it until done), not generating yet.
    @Published private(set) var isWaitingForMediaDownload = false
    /// What isGeneratingMedia is making (the progress view shown).
    @Published private(set) var generatingKind: MediaKind?
    // True only during the explicit, Settings-initiated warm-up download
    // (see downloadImageModel) -- distinct from isGeneratingMedia (a real
    // chat-triggered generation) and NOT included in isBusy, since it's
    // driven from Settings, not the chat input, and shouldn't block
    // sending an unrelated message while it runs in the background.
    @Published private(set) var isDownloadingModel: Bool = false

    // nil means "temporary chat" (see newTemporaryChat()) -- nothing about
    // this conversation is ever written to ChatSessionStore. Non-nil means
    // persistCurrentSession() writes a session file after every completed
    // turn, keyed by this id.
    @Published private(set) var currentSessionID: UUID?
    /// A document is being made again (Make again): the chat is busy.
    @Published private(set) var isRemakingDocument = false
    /// The tool groups this chat has loaded (adr/0020): declared from the
    /// request after the load on, for the rest of the chat.
    @Published private(set) var loadedToolGroups: Set<String> = []
    /// The project's file names as of the last message (ProjectFilesNote).
    private var projectFilesSeen: [String]?
    /// Loaded by a call made after outside text in its turn: loaded at the
    /// start of the user's next message.
    private var pendingToolGroups: Set<String> = []
    @Published private(set) var currentSessionTitle: String = ""
    private var sessionCreatedAt: Date?
    /// When the chat was last written (its file's updatedAt).
    private var sessionUpdatedAt: Date?
    /// The title is the user's or the model's already: no auto-title.
    private var titleIsFinal = false
    /// Bumped by a rename: a title request still running then drops its
    /// answer.
    private var titleRevision = 0
    private var titleTask: Task<Void, Never>?
    /// The chat changed since it was loaded or last written. An unchanged
    /// chat isn't written again: that bumped its updatedAt, so merely
    /// opening another chat moved it to the top of the list.
    private var hasUnsavedChanges = false

    /// A compaction summary is being written (see compactSession).
    @Published private(set) var isCompacting: Bool = false
    private var compactionTask: Task<Void, Never>?

    /// A chat turn (streaming + any tool calls) is in progress.
    var isTurnInProgress: Bool { isStreaming || isGeneratingMedia || isRunningTools }
    /// Anything that changes `messages` is running: compaction too, so a
    /// second Compact (or a send) can't work on a stale message range.
    var isBusy: Bool { isTurnInProgress || isCompacting || isRemakingDocument }

    private let toolbox: ChatToolbox
    /// Another tab is unloading the model for an image, or has it unloaded
    /// (ChatTabs): an answer waits for it to come back.
    var isAnotherChatUnloadingModel: () -> Bool = { false }
    /// Another chat's answer is on its way (ChatTabs).
    var isAnotherChatStreaming: () -> Bool = { false }
    /// This chat unloads the model for an image and reloads it after:
    /// announced before the unload, so other tabs wait from the start.
    @Published private(set) var isUnloadingModelForMedia = false
    private var imageTool: ImageToolRunner { toolbox.imageGeneration }
    private var mfluxManager: MfluxManager { imageTool.mflux }
    private var mfluxStatusCancellable: AnyCancellable?
    private var mfluxProgressCancellable: AnyCancellable?
    private var mfluxPreviewCancellable: AnyCancellable?
    private var memoryRemovedCancellable: AnyCancellable?
    private var musicTool: MusicToolRunner { toolbox.musicGeneration }
    private var musicManager: MusicManager { musicTool.music }
    private var musicStatusCancellable: AnyCancellable?
    private var musicProgressCancellable: AnyCancellable?

    private let transport = ChatTransport()
    /// Bumped by cancel(): a tool round scheduled before a Stop doesn't run.
    private var turnToken = 0
    private var decoder = SSEDecoder()
    // See resetConversationState(): async continuations capture this and
    // drop their result if the conversation was replaced meanwhile.
    private(set) var conversationEpoch = 0
    private var approxCompletionTokens: Int = 0
    private var usageCompletionTokens: Int?
    /// The turn's answer details so far: one request per round, set on its
    /// answer when the turn ends (AnswerStats). nil between turns.
    private var turnStats: AnswerStats?
    private var turnStartDate: Date?
    /// The running request's usage, as the server reports it.
    private var requestStats = AnswerStats.Request()
    /// This chat's prompt-token estimate (adr/0012), calibrated by each
    /// response's usage against the request it answered.
    private var tokenEstimator = PromptTokenEstimator()
    /// The memory block this chat got (adr/0024), kept with it so its
    /// system prompt stays the same while the notes in it don't change.
    @Published private(set) var memorySnapshot: MemorySnapshot?
    /// The last seq a user message of this chat got (ChatMessage.seq).
    private var lastSeq = 0
    /// Queues the chat for memory once it's been quiet a while.
    private var memoryIdleWork: DispatchWorkItem?
    /// A request's shape for the estimate: its size, how many messages of
    /// the history it sent, and the rest serialized -- the system prompt
    /// and parameters, and each tool declaration by name; and its model
    /// (whose pinned-file ratio its count teaches), its pinned block's
    /// bytes and its framing without that block.
    private struct SentRequest {
        var measure: PromptTokenEstimator.Measure
        var historyCount: Int
        var framing: Framing
        var modelPath: String?
        var pinnedBytes: Int
        var unpinnedFraming: Framing
        var carriesPins: Bool
    }
    private struct Framing: Equatable {
        var base: Data
        var tools: [String: Data]

        /// The same rest, or only fewer declarations (tools no longer
        /// offered: their tokens counted anyway).
        func isCovered(by counted: Framing) -> Bool {
            base == counted.base && tools.allSatisfy { counted.tools[$0.key] == $0.value }
        }
    }
    /// The last request sent, and the last one the server counted (what
    /// tokenEstimator's calibration is of).
    private var lastRequest: SentRequest?
    private var countedRequest: SentRequest?
    /// The tools the last request declared: what the turn keeps once a
    /// request of it was long (ChatToolbox.keepDeclarations).
    private var lastSentTools: [[String: Any]] = []
    private var lastSentToolsEpoch = 0
    private var assistantMessageIndex: Int?
    /// This response may close a stray thinking block (StrayThinkEnd): its
    /// request turned thinking off in a template that thinks in <think>.
    private var strayThinkEndPossible = false

    private struct RequestContext {
        var port: Int
        var modelAlias: String
        var settings: ChatSettings
        var server: ServerManager
    }
    private var pendingRequestContext: RequestContext?
    /// The running tool round -- Stop cancels it.
    private var toolTask: Task<Void, Never>?
    private let maxToolCallsPerRound = 8
    // A model that keeps calling a tool after being refused (cap reached,
    // tool off) would otherwise loop request -> refusal -> request forever.
    private var toolRoundsThisTurn = 0
    /// What each call already run in this turn answered, by its name and
    /// arguments: the same call again (a small model looping on a result it
    /// didn't follow) gets that answer back, not a second run.
    private var turnCallResults: [String: String] = [:]
    /// The turn's limit on tool rounds: the profile's (Settings › Profiles),
    /// read as the turn starts.
    private var maxToolRoundsPerTurn = 10

    init(mflux: MfluxManager? = nil, music: MusicManager? = nil) {
        toolbox = ChatToolbox(mflux: mflux, music: music)
        musicStatusCancellable = musicTool.music.$statusText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.musicStatusText = $0 }
        musicProgressCancellable = musicTool.music.$progress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.musicProgress = $0 }
        mfluxStatusCancellable = mfluxManager.$statusText
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.mfluxStatusText = $0 }
        mfluxProgressCancellable = mfluxManager.$stepProgress
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.mfluxStepProgress = $0 }
        mfluxPreviewCancellable = mfluxManager.$previewImage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.mfluxPreviewImage = $0 }
        // Synchronous, on the main thread MemoryManager posts on: the block
        // goes before anything saves this chat again.
        memoryRemovedCancellable = NotificationCenter.default.publisher(for: .memoryNotesRemoved)
            .sink { [weak self] note in
                guard let ids = note.userInfo?["ids"] as? Set<String> else { return }
                MainActor.assumeIsolated { self?.memoryNotesRemoved(ids) }
            }
        // Every launch starts a fresh persistent session by default (see
        // ChatSessionStore) -- picking up an older one is an explicit
        // History action (ContentView), and newTemporaryChat() is the
        // opt-out for a one-off that shouldn't be logged at all.
        newSession()
    }

    // MARK: - Sessions

    /// Starts a brand-new persistent session -- nothing is written to disk
    /// until the first completed turn (see persistCurrentSession()), so an
    /// abandoned empty session never litters the sessions directory.
    func newSession() {
        resetConversationState()
        messages.removeAll()
        let id = UUID()
        currentSessionID = id
        folderChatID = Self.folderChatID(id)
        currentSessionTitle = ""
        sessionCreatedAt = Date()
        titleIsFinal = false
    }

    /// Nothing typed or generated in this chat is ever written anywhere --
    /// currentSessionID stays nil, so persistCurrentSession() is a no-op
    /// for the whole lifetime of this conversation.
    func newTemporaryChat() {
        resetConversationState()
        // Settings' default as the chat starts: changing it later leaves
        // this chat as it is.
        temporaryToolsChoice = .start(withoutTools: UserDefaults.standard[Pref.temporaryChatsWithoutTools])
        messages.removeAll()
        currentSessionID = nil
        folderChatID = Self.folderChatID(nil)
        currentSessionTitle = ""
        sessionCreatedAt = nil
    }

    /// Everything that must not survive a switch to another conversation.
    /// Async turn steps (image generation, compaction) outlive the switch;
    /// bumping `conversationEpoch` makes them drop their result instead of
    /// landing in the new chat (adr/0003), and cancelling the transport
    /// drops the abandoned stream's late callbacks.
    private func resetConversationState() {
        // A temporary chat's own tools go with it.
        temporaryToolsChoice = nil
        // Left: what it said goes to memory now (adr/0024).
        queueForMemory()
        memoryIdleWork?.cancel()
        memoryIdleWork = nil
        AudioPlayback.shared.stop(ifAnyOf: messages)   // this chat's song leaves the screen
        cancel()
        titleTask?.cancel()
        titleTask = nil
        conversationEpoch += 1
        endFolderChat()
        assistantMessageIndex = nil
        pendingRequestContext = nil
        decoder = SSEDecoder()
        errorText = nil
        lastTokensPerSecond = nil
        toolbox.startTurn()
        // A new message: the answer being read stops.
        SpokenAnswers.shared.stop()
        toolRoundsThisTurn = 0
        turnCallResults = [:]
        turnStats = nil
        tokenEstimator = PromptTokenEstimator()
        lastRequest = nil
        countedRequest = nil
        loadedToolGroups = []
        pendingToolGroups = []
        projectFilesSeen = nil
        memorySnapshot = nil
        lastSeq = 0
    }

    /// The user loads a tool group from the + menu (adr/0020): declared
    /// from this message on, saved with the chat.
    func loadToolGroup(_ name: String) {
        guard ToolGroups.named(name) != nil, !loadedToolGroups.contains(name) else { return }
        loadedToolGroups.insert(name)
        toolbox.toolGroupsChanged()
        turnCallResults.removeAll()
        hasUnsavedChanges = true
        if !messages.isEmpty { persistCurrentSession() }
    }

    func loadSession(_ file: ChatSessionFile) {
        resetConversationState()
        let imagesDir = ChatSessionStore.imagesDir(for: file.id)
        messages = file.messages.map { pm in
            let images = pm.imageFilenames.compactMap { FileManager.default.contents(atPath: imagesDir + "/" + $0) }
            var message = ChatMessage(
                role: pm.role, content: pm.content, reasoning: pm.reasoning, images: images,
                imageDurations: pm.imageDurations, imagePrompts: pm.imagePrompts, isSummary: pm.isSummary,
                sources: pm.sources
            )
            // The files they came from: saved again under the same names.
            message.imageFilenames = images.count == pm.imageFilenames.count ? pm.imageFilenames : []
            message.citations = pm.citations ?? []
            message.answerStats = pm.answerStats
            message.projectFilesAdded = pm.projectFilesAdded ?? []
            message.shared = pm.shared ?? []
            message.mcpCalls = pm.mcpCalls ?? []
            message.seq = pm.seq
            message.sentAt = pm.sentAt
            message.modelPath = pm.model
            if pm.imageSources.count == images.count { message.imageSources = pm.imageSources }
            let audios = pm.audioFilenames.compactMap { FileManager.default.contents(atPath: imagesDir + "/" + $0) }
            if audios.count == pm.audioFilenames.count {
                message.audios = audios
                message.audioFilenames = pm.audioFilenames
                message.audioPrompts = pm.audioPrompts
                message.audioDurations = pm.audioDurations
                if pm.audioSources.count == audios.count { message.audioSources = pm.audioSources }
            }
            message.documents = (pm.documents ?? []).filter { FileManager.default.fileExists(atPath: imagesDir + "/" + $0.filename) }
            return message
        }
        currentSessionID = file.id
        loadedToolGroups = Set((file.loadedToolGroups ?? []).filter { ToolGroups.named($0) != nil })
        projectFilesSeen = file.projectFilesSeen
        memorySnapshot = file.memorySnapshot
        // Numbers for user messages from before seqs, after any saved --
        // and after memory's watermark: a chat file older than the queue (a
        // crash at quit) mustn't hand out a number memory already read.
        lastSeq = max(file.lastSeq ?? 0, messages.compactMap(\.seq).max() ?? 0,
                      MemoryManager.shared.file.watermark(file.id) ?? 0)
        for i in messages.indices where messages[i].role == "user" && messages[i].seq == nil {
            lastSeq += 1
            messages[i].seq = lastSeq
        }
        pendingToolGroups = Set((file.pendingToolGroups ?? []).filter { ToolGroups.named($0) != nil }).subtracting(loadedToolGroups)
        folderChatID = Self.folderChatID(file.id)
        currentSessionTitle = file.title
        sessionCreatedAt = file.createdAt
        sessionUpdatedAt = file.updatedAt
        // An untitled one (an empty chat kept on disk, e.g. Getting
        // Started's) still gets its title from its first exchange.
        titleIsFinal = !file.title.isEmpty
        hasUnsavedChanges = false
    }

    /// Renames the chat on screen: through here, not the session file --
    /// the next turn rewrites that file with this title.
    func renameCurrentSession(_ title: String) {
        currentSessionTitle = title
        titleIsFinal = true
        titleRevision += 1
        titleTask?.cancel()
        hasUnsavedChanges = true
        persistCurrentSession()
    }

    private static let titleSystemPrompt = """
        Write a short title for this conversation: at most six words, in the language the user \
        wrote in, no quotes, no trailing period. Reply with the title only.
        """

    /// After a new chat's first answer: the model names the chat, as the
    /// first 48 characters of the question often don't say much. Once per
    /// chat; a rename (or a failure) leaves it at that.
    /// Cancelled by a rename and by leaving the chat (resetConversationState),
    /// so it doesn't keep the one server busy for nothing.
    func generateTitleIfNeeded(port: Int, modelAlias: String) {
        guard currentSessionID != nil, !titleIsFinal,
              let question = messages.first(where: { $0.role == "user" && !$0.isToolContext }),
              let answer = messages.last(where: { $0.role == "assistant" && !$0.content.isEmpty && !$0.isSummary })
        else { return }
        let epoch = conversationEpoch
        let revision = titleRevision
        let requestMessages: [[String: Any]] = [
            ["role": "system", "content": Self.titleSystemPrompt],
            ["role": "user", "content": "User: \(question.content.prefix(1500))\n\nAssistant: \(answer.content.prefix(1500))"],
        ]
        guard let request = ChatRequestBuilder.completion(port: port, modelAlias: modelAlias, messages: requestMessages) else { return }
        titleIsFinal = true
        titleTask = Task { [weak self] in
            guard let raw = try? await ChatTransport.completion(request), !Task.isCancelled,
                  let title = cleanedChatTitle(raw),
                  let self, epoch == self.conversationEpoch, revision == self.titleRevision else { return }
            self.currentSessionTitle = title
            self.hasUnsavedChanges = true
            self.persistCurrentSession()
        }
    }

    /// Called after every turn that ends with no pending tool call (see
    /// continueWithPendingToolCalls) -- a no-op for a temporary chat
    /// (currentSessionID == nil). "tool" role messages are dropped; a
    /// content-less assistant message is only dropped if it also carries
    /// no image (an image-only tool-call-carrier message is real content
    /// now that images are persisted, not plumbing to discard).
    /// `touch`: the chat counts as changed now (false: written for
    /// bookkeeping, it keeps its place in the list). False when it
    /// couldn't be written.
    @discardableResult
    private func persistCurrentSession(touch: Bool = true) -> Bool {
        scheduleMemoryIdle()
        guard let sessionID = currentSessionID, hasUnsavedChanges else { return true }
        let imagesDir = ChatSessionStore.imagesDir(for: sessionID)
        var pendingImageWrites: [(path: String, data: Data)] = []
        // Documents' files are written when they're made: only kept.
        var documentFiles = Set<String>()

        // Before the tool messages they come from are dropped.
        let sources = ChatMessage.sourcesByAnswer(messages)
        let citations = ChatMessage.citationsByAnswer(messages)
        var persisted = messages.compactMap { msg -> PersistedMessage? in
            guard msg.role != "tool", !msg.isToolContext else { return nil }
            if msg.role == "assistant", msg.content.isEmpty, msg.reasoning.isEmpty, !msg.hasMedia, msg.mcpCalls.isEmpty { return nil }
            // Keyed by this message's own (stable for its lifetime) id, so
            // re-persisting the same session after a later turn doesn't
            // re-derive different filenames for images already on disk.
            let filenames = msg.images.enumerated().map { i, _ in
                i < msg.imageFilenames.count ? msg.imageFilenames[i] : "\(msg.id.uuidString)-\(i).png"
            }
            for (i, data) in msg.images.enumerated() {
                pendingImageWrites.append((imagesDir + "/" + filenames[i], data))
            }
            // Music beside the images (.m4a; songs from before are .wav).
            let audioNames = msg.audios.enumerated().map { i, data in
                i < msg.audioFilenames.count ? msg.audioFilenames[i] : Self.audioFilename(msg.id, i, data)
            }
            for (i, data) in msg.audios.enumerated() {
                pendingImageWrites.append((imagesDir + "/" + audioNames[i], data))
            }
            var persisted = PersistedMessage(
                role: msg.role, content: msg.content, reasoning: msg.reasoning, isSummary: msg.isSummary,
                imageFilenames: filenames, imageDurations: msg.imageDurations, imagePrompts: msg.imagePrompts,
                sources: sources[msg.id] ?? []
            )
            persisted.audioFilenames = audioNames
            persisted.audioPrompts = msg.audioPrompts
            persisted.audioDurations = msg.audioDurations
            persisted.imageSources = msg.imageSources.count == msg.images.count ? msg.imageSources : []
            persisted.audioSources = msg.audioSources.count == msg.audios.count ? msg.audioSources : []
            persisted.citations = citations[msg.id]
            persisted.answerStats = msg.answerStats
            persisted.documents = msg.documents.isEmpty ? nil : msg.documents
            persisted.projectFilesAdded = msg.projectFilesAdded.isEmpty ? nil : msg.projectFilesAdded
            persisted.shared = msg.shared.isEmpty ? nil : msg.shared
            persisted.mcpCalls = msg.mcpCalls.isEmpty ? nil : msg.mcpCalls
            persisted.seq = msg.seq
            persisted.sentAt = msg.sentAt
            persisted.model = msg.modelPath
            for document in msg.documents {
                documentFiles.insert(document.filename)
                if let thumbnail = document.thumbnail { documentFiles.insert(thumbnail) }
            }
            return persisted
        }
        guard !persisted.isEmpty else { return true }

        var mediaMissing = false
        if !pendingImageWrites.isEmpty {
            try? FileManager.default.createDirectory(atPath: imagesDir, withIntermediateDirectories: true)
            for (path, data) in pendingImageWrites where !FileManager.default.fileExists(atPath: path) {
                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            // A file that couldn't be written (a full disk): the chat is saved
            // without it rather than listing what isn't there (the text still
            // is); the next save tries the file again.
            let missing = Set(pendingImageWrites.filter { !FileManager.default.fileExists(atPath: $0.path) }
                .map { ($0.path as NSString).lastPathComponent })
            if !missing.isEmpty {
                persisted = persisted.map { $0.withoutFiles(missing) }
                mediaMissing = true
            }
        }
        let referenced = Set(pendingImageWrites.map { ($0.path as NSString).lastPathComponent }).union(documentFiles)

        if currentSessionTitle.isEmpty, let firstUser = messages.first(where: { $0.role == "user" }) {
            currentSessionTitle = String(firstUser.content.prefix(48))
        }
        let title = currentSessionTitle.isEmpty ? "New chat" : currentSessionTitle
        let file = ChatSessionFile(
            id: sessionID,
            title: title,
            createdAt: sessionCreatedAt ?? Date(),
            updatedAt: touch ? Date() : (sessionUpdatedAt ?? Date()),
            messages: persisted,
            loadedToolGroups: loadedToolGroups.isEmpty ? nil : loadedToolGroups.sorted(),
            pendingToolGroups: pendingToolGroups.isEmpty ? nil : pendingToolGroups.sorted(),
            projectFilesSeen: projectFilesSeen,
            memorySnapshot: memorySnapshot,
            lastSeq: lastSeq > 0 ? lastSeq : nil
        )
        // Images no message refers to any more (compacted, regenerated):
        // only once the chat that no longer lists them is on disk.
        guard ChatSessionStore.save(file) else { return false }
        sessionUpdatedAt = file.updatedAt
        // Still to write: the next save (a later turn, leaving the chat)
        // tries the media again.
        hasUnsavedChanges = mediaMissing
        for name in (try? FileManager.default.contentsOfDirectory(atPath: imagesDir)) ?? [] where !referenced.contains(name) {
            try? FileManager.default.removeItem(atPath: imagesDir + "/" + name)
        }
        return true
    }

    private static let compactionSystemPrompt = """
        You are compacting an ongoing chat conversation to save context space. You'll be shown a \
        chunk of earlier turns from the middle of the conversation (a beginning and an end are \
        being kept as-is around it). Write a single concise paragraph -- not a list, not \
        commentary addressed to anyone -- that preserves: what the user asked for or wanted; what \
        was concluded, established as fact, or decided; concrete details a later turn might depend \
        on again (names, numbers, file paths, chosen options, preferences); and the state of \
        anything left unresolved. Write it as compressed background information for whoever \
        continues this conversation next, not as a message to the user.
        """

    /// Replaces messages[keepStart..<(count-keepEnd)] with one synthetic
    /// summary message generated by the model itself, cutting overall
    /// message/token count without losing the substance of what happened
    /// in between. No-op if there isn't enough in the middle to bother
    /// compacting. See ContentView for the keepStart/keepEnd Settings.
    func compactSession(port: Int, modelAlias: String, settings: ChatSettings, keepStart: Int, keepEnd: Int) async {
        guard !isBusy else { return }
        isCompacting = true
        let work = Task { @MainActor in
            await self.runCompaction(port: port, modelAlias: modelAlias, keepStart: keepStart, keepEnd: keepEnd)
        }
        compactionTask = work
        await work.value
        compactionTask = nil
        isCompacting = false
    }

    /// The part compaction replaces: from the first user turn at or after
    /// `keepStart` to the last one starting at or before `count - keepEnd`
    /// -- whole turns only (a tool round split across the cut would leave
    /// a tool result without its call, or a call without results), and
    /// only up to the first turn with an image or music (it would be gone
    /// from the chat, and its file deleted). Nil when there's nothing worth it.
    static func compactionRange(_ messages: [ChatMessage], keepStart: Int, keepEnd: Int) -> Range<Int>? {
        func isTurnStart(_ i: Int) -> Bool { messages[i].role == "user" && !messages[i].isToolContext }
        guard messages.count > keepStart + keepEnd + 1 else { return nil }
        // An earlier summary is compacted again with the rest (else every
        // compaction would leave its summary behind for good).
        guard let start = (keepStart..<messages.count).first(where: { isTurnStart($0) || messages[$0].isSummary }) else { return nil }
        var end = messages.count - keepEnd
        if let media = messages.indices.first(where: { $0 >= start && messages[$0].hasMedia }) {
            end = min(end, media)
        }
        while end > start, end < messages.count, !isTurnStart(end) { end -= 1 }
        guard end > start + 1, end < messages.count else { return nil }
        return start..<end
    }

    private func runCompaction(port: Int, modelAlias: String, keepStart: Int, keepEnd: Int) async {
        guard let middleRange = Self.compactionRange(messages, keepStart: keepStart, keepEnd: keepEnd) else { return }
        let middle = Array(messages[middleRange])

        // Without tool results: file (or web) text must not come back as a
        // trusted summary (adr/0012). Citation markers stay in the answers' text as they are.
        let transcript = CompactionTranscript.make(middle.map {
            CompactionTranscript.Line(role: $0.role, content: $0.content, reasoning: $0.reasoning, isToolContext: $0.isToolContext)
        })

        let requestMessages: [[String: Any]] = [
            ["role": "system", "content": Self.compactionSystemPrompt],
            ["role": "user", "content": transcript],
        ]

        let epoch = conversationEpoch
        do {
            guard let request = ChatRequestBuilder.completion(port: port, modelAlias: modelAlias, messages: requestMessages) else {
                throw URLError(.badURL)
            }
            let summary = try await ChatTransport.completion(request)
            // Switched to another session while the summary was being
            // written: middleRange indexes the OLD message list -- splicing
            // it into the new one would inject (and persist) the old
            // conversation's summary there.
            guard epoch == conversationEpoch, !Task.isCancelled, middleRange.upperBound <= messages.count else { return }
            // What memory hasn't read of it goes to the queue first: the
            // summary is never evidence. Not written: the originals stay.
            guard queueForMemory() else {
                errorText = NSLocalizedString("Compaction stopped: memory couldn't save what this chat said.", comment: "")
                return
            }
            messages.replaceSubrange(middleRange, with: [ChatMessage(role: "assistant", content: summary, isSummary: true)])
            // Chosen again for what the chat is now (adr/0024).
            memorySnapshot = nil
            persistCurrentSession()
        } catch {
            guard epoch == conversationEpoch, !Task.isCancelled else { return }
            errorText = String(format: NSLocalizedString("Compaction failed: %@", comment: ""), error.localizedDescription)
        }
    }

    func send(
        prompt: String, images: [Data] = [], audios: [Data] = [], shared: [SharedContext] = [], port: Int, modelAlias: String,
        settings: ChatSettings, server: ServerManager
    ) {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty || !audios.isEmpty
            || !shared.isEmpty else { return }
        // Groups loaded after outside text in an earlier turn: from this
        // message on (adr/0020).
        if !pendingToolGroups.isEmpty {
            loadedToolGroups.formUnion(pendingToolGroups)
            pendingToolGroups = []
            hasUnsavedChanges = true
        }
        toolbox.startTurn()
        // A new message: the answer being read stops (adr/0016).
        SpokenAnswers.shared.stop()
        toolRoundsThisTurn = 0
        turnCallResults = [:]
        turnStats = nil
        var message = ChatMessage(role: "user", content: prompt, images: images)
        // Recordings (adr/0023): played back in the bubble, sent as audio.
        message.audios = audios
        message.audioPrompts = audios.map { _ in NSLocalizedString("Recording", comment: "a spoken message's caption") }
        message.projectFilesAdded = projectFilesSinceLastMessage()
        message.shared = shared
        // Memory meets the chat (from its start when new, from now when
        // opened again) and numbers the message (adr/0024).
        if let session = currentSessionID, MemoryManager.shared.isEnabled {
            let from = lastSeq
            MemoryManager.shared.change { $0.meet(session, from: from) }
        }
        lastSeq += 1
        message.seq = lastSeq
        message.sentAt = Date()
        message.modelPath = settings.modelPath
        messages.append(message)
        GettingStarted.noteMessage(inProject: currentSessionID.flatMap { ChatLibraryStore.shared.library.projectContext(forChat: $0)?.id })
        startTurn(port: port, modelAlias: modelAlias, settings: settings, server: server)
    }

    /// The project's documents added since this chat's last message (a file
    /// dropped on it, the + menu, the Files window, another chat), and the
    /// names recorded for the next one. A temporary chat has no project;
    /// a project whose documents aren't loaded yet changes nothing.
    private func projectFilesSinceLastMessage() -> [String] {
        guard let session = currentSessionID else { return [] }
        guard let project = ChatLibraryStore.shared.library.projectContext(forChat: session) else {
            // Not in one: whatever a project brings later is new.
            if projectFilesSeen != [] { projectFilesSeen = []; hasUnsavedChanges = true }
            return []
        }
        // Project files off: no project_files to point at.
        guard ProjectIndexer.shared.isEnabled else { return [] }
        // No index yet is no files (a project made empty); an index not
        // opened yet is unknown: nothing recorded.
        let hasIndex = FileManager.default.fileExists(
            atPath: ChatLibraryStore.projectStorage.directory(for: project.id) + "/" + ProjectIndex.databaseName)
        guard let documents = ProjectIndexer.shared.documents[project.id] ?? (hasIndex ? nil : []) else { return [] }
        let names = documents.map(\.name)
        let added = projectFilesSeen.map { ProjectFilesNote.added(current: names, seen: $0) } ?? []
        if projectFilesSeen != names { projectFilesSeen = names; hasUnsavedChanges = true }
        return added
    }

    /// The chat's project as the library has it now (adr/0012): read as a
    /// turn starts, so a move, an edit of its instructions or its deletion
    /// applies from the next message. A temporary chat has none.
    private func withProject(_ settings: ChatSettings) -> ChatSettings {
        var settings = settings
        settings.project = currentSessionID.flatMap { ChatLibraryStore.shared.library.projectContext(forChat: $0) }
        settings.folders = folderChat
        settings.documentsSession = UserDefaults.standard[Pref.documentsEnabled] ? currentSessionID : nil
        settings.mcpChat = currentSessionID != nil
        settings.loadedToolGroups = loadedToolGroups
        settings.memoryBlock = memoryBlock(project: settings.project?.id, contextTokens: settings.maxTokensCap)
        return settings
    }

    /// The chat's memory block (adr/0024): the one it has while its notes
    /// stand, else chosen anew. None in a temporary chat.
    private func memoryBlock(project: UUID?, contextTokens: Int) -> String? {
        guard currentSessionID != nil else { return nil }
        let estimator = tokenEstimator
        let next = MemoryManager.shared.snapshot(current: memorySnapshot, project: project, contextTokens: contextTokens) {
            estimator.estimate(PromptTokenEstimator.Measure(bytes: $0.utf8.count))
        }
        if next != memorySnapshot {
            memorySnapshot = next
            hasUnsavedChanges = true
        }
        return next.flatMap { $0.text.isEmpty ? nil : $0.text }
    }

    /// The chat's new user messages to memory's queue (adr/0024): when it
    /// goes quiet, is left, compacted, or the app quits. Not a temporary
    /// chat; nothing with memory off or the chat opted out (the store
    /// decides). Each with the start of the answer before it, for context.
    /// False only when there was something to queue and it couldn't be
    /// saved.
    @discardableResult
    func queueForMemory() -> Bool {
        guard let session = currentSessionID, MemoryManager.shared.isEnabled else { return true }
        // The answer to a message memory never read (before it met the
        // chat: opted out, memory off) isn't context either.
        let items = memoryReading(readFrom: MemoryManager.shared.file.met(session) ?? .max, date: Date())
        guard let mark = MemoryManager.shared.file.watermark(session), items.contains(where: { $0.seq > mark }) else { return true }
        let project = ChatLibraryStore.shared.library.projectContext(forChat: session)?.id
        return MemoryManager.shared.change { $0.enqueue(chat: session, project: project, messages: items, now: Date()) }
    }

    /// "Learn from past chats now": what this chat said before memory met
    /// it is queued too, then what's new. True when anything was queued.
    @discardableResult
    func queuePastForMemory() -> Bool {
        guard let session = currentSessionID, MemoryManager.shared.isEnabled, !messages.isEmpty, !isBusy else { return false }
        // The numbers loadSession gave messages from before seqs are written
        // first: read now, they mustn't be numbered anew when it's opened again.
        hasUnsavedChanges = true
        guard persistCurrentSession(touch: false) else { return false }
        let items = memoryReading(readFrom: 0, date: sessionCreatedAt ?? Date())
        let project = ChatLibraryStore.shared.library.projectContext(forChat: session)?.id
        var queued = false
        MemoryManager.shared.change { queued = $0.enqueuePast(chat: session, project: project, messages: items, now: Date()) }
        let before = MemoryManager.shared.file.queue.count
        queueForMemory()
        return queued || MemoryManager.shared.file.queue.count > before
    }

    private func memoryReading(readFrom: Int, date: Date) -> [MemoryBatchMessage] {
        MemoryBatchMessage.reading(messages.filter { !$0.isToolContext }.map {
            MemoryBatchMessage.Turn(role: $0.role, text: $0.content, isSummary: $0.isSummary, seq: $0.seq, date: $0.sentAt, model: $0.modelPath)
        }, readFrom: readFrom, date: date)
    }

    /// Quiet for the settings' minutes after its last change: queued.
    private func scheduleMemoryIdle() {
        memoryIdleWork?.cancel()
        guard currentSessionID != nil, MemoryManager.shared.isEnabled else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isBusy else { return }
                self.queueForMemory()
            }
        }
        memoryIdleWork = work
        // Right after the answer (the setting): a few seconds, so a quick
        // follow-up comes first; any request stops a reading anyway.
        let seconds = UserDefaults.standard[Pref.memoryReadRightAway] ? 8 : max(1, UserDefaults.standard[Pref.memoryIdleMinutes]) * 60
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
    }

    /// Notes were forgotten: a block holding one goes now, before this
    /// chat saves it again; the next turn chooses anew.
    private func memoryNotesRemoved(_ ids: Set<String>) {
        guard let snapshot = memorySnapshot, !ids.isDisjoint(with: snapshot.noteIDs) else { return }
        memorySnapshot = nil
        hasUnsavedChanges = true
    }

    // MARK: - Folder access (adr/0014)

    /// The chat for the folder tools; nil while the feature is off.
    var folderChat: FolderChat? {
        FolderAccessManager.shared.isEnabled ? FolderChat(id: folderChatID, temporary: currentSessionID == nil) : nil
    }

    /// The chat is left (another one, a closed tab): its folder grants for
    /// the chat, denies and pending plan end, and their cards go.
    private func endFolderChat() {
        mcpPrompt?.resolve(nil)
        mcpPrompt = nil
        mcpChatAllowances = [:]
        folderPrompt?.resolve(nil)
        folderPrompt = nil
        folderPlan = nil
        FolderAccessManager.shared.endChat(folderChatID)
    }

    /// A folder tool's call asks the user about a folder: the card shows in
    /// the chat and the call waits for it (nil: Stop, another chat).
    /// `chatID` and `token`: the call's chat and turn -- a call that outlived
    /// a switch or a Stop never asks in the chat on screen now.
    func askFolderAccess(_ request: FolderGrantRequest, chatID: String, token: Int) async -> GrantChoice? {
        guard let chat = folderChat, chat.id == chatID, token == turnToken else { return nil }
        let prompt = FolderAccessPrompt(request: request, choices: GrantChoice.offered(temporaryChat: chat.temporary), forCall: true)
        folderPrompt?.resolve(nil)
        folderPrompt = prompt
        let answer = await prompt.decide()
        if folderPrompt === prompt { folderPrompt = nil }
        FolderAccessManager.shared.refresh()
        return answer
    }

    /// An MCP call asks the user (adr/0027): "Allow for This Chat" given
    /// earlier for this definition answers at once -- unless the turn has
    /// outside text; else the card shows and the call waits (nil: Stop,
    /// another chat).
    func askMCP(_ request: MCPCallRequest, chatID: String, token: Int) async -> MCPCallChoice? {
        guard folderChatID == chatID, token == turnToken else { return nil }
        let key = MCPApproval.key(tool: request.tool.name, action: request.action)
        if request.allowancesHold, request.chatAllowanceUsable,
           mcpChatAllowances[request.server.id]?[key] == request.tool.definitionHash { return .allowOnce }
        let prompt = MCPCallPrompt(request: request)
        mcpPrompt?.resolve(nil)
        mcpPrompt = prompt
        let answer = await prompt.decide()
        if mcpPrompt === prompt { mcpPrompt = nil }
        if answer == .allowForChat || answer == .allowAlways || answer == .allowServerAlways, request.allowancesHold {
            mcpChatAllowances[request.server.id, default: [:]][key] = request.tool.definitionHash
        }
        if answer == .allowAlways, request.allowancesHold {
            MCPHub.shared.setRunWithoutAsking(request.server.id, tool: request.tool, action: request.action, true)
        }
        if answer == .allowServerAlways, request.allowancesHold, let server = MCPHub.shared.server(request.server.id) {
            MCPHub.shared.setRunWithoutAsking(server.id, tools: server.visibleTools, true)
        }
        return answer
    }

    /// Allow Folder… in the chat's menu: the user picks a folder, then how
    /// long (a card in the chat); the model may ask again after a deny.
    func allowFolder(level: FolderAccessLevel) {
        guard let chat = folderChat, !(chat.temporary && level > .read) else { return }
        // A call is waiting on its own question: that one first.
        guard folderPrompt?.forCall != true else { return }
        let message = level == .change
            ? NSLocalizedString("Choose a folder the chat may propose changes in. You approve every change.", comment: "")
            : NSLocalizedString("Choose a folder the chat may look in.", comment: "")
        guard let picked = FolderAccessManager.shared.pickFolder(message: message) else { return }
        switch picked {
        case .failure(let error):
            errorText = String(format: NSLocalizedString("That folder can't be shared with the chat: %@", comment: ""), FolderAccessManager.message(error))
        case .success(let root):
            let prompt = FolderAccessPrompt(request: FolderGrantRequest(root: root, level: level),
                                            choices: GrantChoice.offered(temporaryChat: chat.temporary, forCall: false), forCall: false)
            prompt.onAnswer = { [weak prompt] choice in
                do {
                    try FolderAccessManager.shared.userGrant(root, level: level, choice: choice, chat: chat)
                } catch {
                    prompt?.error = FolderAccessManager.message(error)
                }
            }
            prompt.onDone = { [weak self, weak prompt] in
                if let self, self.folderPrompt === prompt { self.folderPrompt = nil }
            }
            folderPrompt = prompt
        }
    }

    /// The folders this chat may use now, for its menu.
    var accessibleFolders: [FolderGrant] {
        guard let chat = folderChat else { return [] }
        return FolderAccessManager.shared.service.accessibleFolders(chat)
    }

    /// The pending plan as the store has it now: a new card, or the card's
    /// newer revision; none once it's gone (a result card stays).
    func refreshFolderPlan() {
        guard let plan = FolderAccessManager.shared.service.plans.pending(chatID: folderChatID) else {
            if folderPlan?.isReviewing == true { folderPlan = nil }
            return
        }
        if let card = folderPlan, card.isReviewing, card.review.plan.id == plan.id {
            card.update(plan)
        } else if folderPlan?.isBusy != true {
            // A new plan: in place of the last one's result.
            let card = FolderPlanModel(review: PlanReview(plan: plan), chatID: folderChatID)
            // A plan proposed while this one ran shows once it's done.
            card.onSettled = { [weak self] in self?.refreshFolderPlan() }
            folderPlan = card
        }
    }

    /// The plan card's Close (or Cancel): a plan waiting behind it shows.
    func dismissFolderPlan() {
        folderPlan = nil
        refreshFolderPlan()
    }

    /// Settings turned folder access off: the plan waiting for approval and
    /// any open prompt go (a running plan finishes; its result stays).
    func folderAccessTurnedOff() {
        folderPrompt?.resolve(nil)
        folderPrompt = nil
        FolderAccessManager.shared.service.plans.cancel(chatID: folderChatID)
        if folderPlan?.isReviewing == true { folderPlan = nil }
    }

    /// The turn's first request, with its project, that project's file
    /// counts (which project_files modes it declares) and its pinned files
    /// -- read first, off the main thread, while the turn already shows as
    /// busy. A Stop or another chat meanwhile drops it.
    private func startTurn(port: Int, modelAlias: String, settings: ChatSettings, server: ServerManager) {
        // A window, the screen or a page shown in this chat (adr/0030) --
        // its text, or a page's title and address -- goes with every
        // request after: outside text from each turn's start.
        if messages.contains(where: { $0.role == "user" && !$0.shared.isEmpty }) {
            toolbox.noteSharedText()
        }
        let base = withTemporaryChat(withProject(settings))
        guard let project = base.project, ProjectIndexer.shared.isEnabled else {
            return startAssistantResponse(port: port, modelAlias: modelAlias, settings: base, server: server)
        }
        isStreaming = true
        let token = turnToken, epoch = conversationEpoch
        Task { [weak self] in
            let files = await ProjectIndexer.shared.summary(for: project.id)
            let pinned = await ProjectIndexer.shared.pinnedFiles(for: project.id)
            guard let self, token == self.turnToken, epoch == self.conversationEpoch else { return }
            var settings = base
            settings.project?.files = files
            settings = self.withPinnedFiles(pinned, settings, port: port, modelAlias: modelAlias, server: server)
            self.startAssistantResponse(port: port, modelAlias: modelAlias, settings: settings, server: server)
        }
    }

    /// The pinned files the turn's requests carry (adr/0012, "Pinned
    /// files"), fixed for the turn: in pin order, each while it fits what's
    /// left of the model's limit and the request's room (the conversation
    /// counted, the answer and the margin kept free); a line for the rest.
    /// Their pages are what the turn's answers may cite, and file text in
    /// the request drops the trust barrier from the turn's start.
    private func withPinnedFiles(_ pinned: (files: [PinnedFileText], notes: [PinnedFileNote]), _ base: ChatSettings,
                                 port: Int, modelAlias: String, server: ServerManager) -> ChatSettings {
        guard var project = base.project, !pinned.files.isEmpty || !pinned.notes.isEmpty else { return base }
        toolbox.notePinnedText()
        let context = RequestContext(port: port, modelAlias: modelAlias, settings: base, server: server)
        let margin = Int((Double(base.maxTokensCap) * ProjectTextBudget.margin).rounded(.up))
        func settings(_ files: [PinnedFileText], _ left: [PinnedFileNote]) -> ChatSettings {
            var s = base
            project.pinned = files
            project.pinnedLeftOut = pinned.notes + left
            s.project = project
            return s
        }
        // Sized at the model's learned ratio, in the pin limit and in the
        // request's room alike: the request without the files (counted when
        // it was) plus their block at that ratio -- unless this very prefix
        // was counted. At 2 bytes a token a book that fits was left out.
        // The last count, when its request differed only in its pins, is
        // used less nothing of its pinned block (the growth alone added):
        // taking it off at a ratio that may be too low could undercount.
        let ratio = ProjectIndexer.pinBytesPerToken(model: base.modelPath)
        let bare = Self.unpinned(base)
        let unpinnedCount = countedTokenEstimate(context, bare, unpinned: true)
        let rest = unpinnedCount ?? requestTokenEstimate(context, bare)
        let countedPinned = unpinnedCount == nil ? 0 : countedRequest?.pinnedBytes ?? 0
        let chosen = PinnedFiles.select(pinned.files, limitTokens: ProjectIndexer.pinLimit(for: base).tokens,
                                        bytesPerToken: ratio) { files in
            let withFiles = settings(files, [])
            let block = Self.pinnedBlockBytes(withFiles)
            let estimate = countedTokenEstimate(context, withFiles)
                ?? rest + PinTokenRatio.tokens(bytes: max(0, block - countedPinned), bytesPerToken: ratio)
            return estimate + base.maxTokens + margin <= base.maxTokensCap
        }
        if let user = messages.lastIndex(where: { $0.role == "user" && !$0.isToolContext }) {
            messages[user].returnedCitations = PinnedFiles.citations(chosen.files, project: project.id)
        }
        return settings(chosen.files, chosen.left)
    }

    /// Re-runs the last user turn with a fresh generation -- drops the
    /// previous assistant reply (if any) so the retry doesn't just pile up
    /// underneath a garbled/unhelpful one, then asks again with the exact
    /// same prompt.
    /// Saves what's there now (app quit).
    func saveNow() { persistCurrentSession() }

    /// The open session is being deleted: nothing of it is saved again.
    func forgetCurrentSession() { currentSessionID = nil }

    /// Its tab was closed: the turn stops (saved as it is), and nothing
    /// still running -- a title request, a tool round's tail -- may write
    /// this chat again (the chat may be open in another tab by then).
    func close() {
        // Closed: what it said goes to memory now (adr/0024).
        queueForMemory()
        cancel()
        titleTask?.cancel()
        titleTask = nil
        conversationEpoch += 1
        endFolderChat()
        forgetCurrentSession()
    }

    func regenerate(port: Int, modelAlias: String, settings: ChatSettings, server: ServerManager) {
        guard !isBusy else { return }
        AudioPlayback.shared.stop(ifAnyOf: messages)   // the song being played may be the one replaced
        toolbox.startTurn()
        toolRoundsThisTurn = 0
        turnCallResults = [:]
        turnStats = nil
        // The whole last response: assistant turns, tool results and the
        // hidden view_image message, back to the user's own message.
        while let last = messages.last, !(last.role == "user" && !last.isToolContext) {
            messages.removeLast()
        }
        guard messages.last?.role == "user" else { return }
        startTurn(port: port, modelAlias: modelAlias, settings: settings, server: server)
    }

    /// Explicit, Settings-initiated warm-up download for the given image
    /// model -- called before enabling the "Enable image generation"
    /// toggle so the (potentially tens-of-GB) download happens visibly,
    /// up front, not silently the first time a chat message happens to
    /// trigger generate_image. Returns the error on failure (the toggle
    /// stays off in that case) or nil on success.
    func downloadImageModel(_ model: ImageGenModel) async -> Error? {
        isDownloadingModel = true
        defer { isDownloadingModel = false }
        do {
            try await mfluxManager.downloadModel(model)
            return nil
        } catch {
            return error
        }
    }

    /// The same for music generation: mlx-audio and ACE-Step 1.5's
    /// checkpoints, before the toggle turns on.
    func downloadMusicModel(_ model: MusicModel) async -> Error? {
        isDownloadingModel = true
        defer { isDownloadingModel = false }
        do {
            try await musicManager.download(model)
            return nil
        } catch {
            return error
        }
    }

    func isMusicModelReady(_ model: MusicModel) -> Bool { musicManager.isReady(model) }

    /// A model download from Settings (not in the queue) holds the image or
    /// music generator: a granted turn waits for it rather than unloading
    /// the chat model for a "busy" error.
    /// Until no generation runs (either kind: each takes most of the
    /// memory) and the generator this needs isn't downloading a model. A
    /// download of the other kind doesn't hold this one up: a music model
    /// downloading in the background kept an image waiting for its 9 GB.
    private func waitWhileGeneratorsBusy(_ stillCurrent: () -> Bool, image: Bool, music: Bool) async {
        defer { isWaitingForMediaDownload = false }
        while stillCurrent() {
            let generating = mfluxManager.isGenerating || musicManager.isGenerating
            let downloading = (image && mfluxManager.isBusy) || (music && musicManager.isBusy)
            guard generating || downloading else { return }
            isWaitingForMediaDownload = !generating
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// This turn (since the user's last message) has shown something: an
    /// answer, an image, a song.
    private var turnProducedSomething: Bool {
        guard let start = messages.lastIndex(where: { $0.role == "user" && !$0.isToolContext }) else { return false }
        return messages[(start + 1)...].contains {
            $0.role == "assistant" && (!$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.hasMedia)
        }
    }

    /// A call's arguments as Regenerate should run them again: edit_image's
    /// "latest image" pinned to the image it meant then (the result itself
    /// is the latest one afterwards).
    static func pinnedArguments(_ call: ToolCall, chatImageCount: Int) -> String {
        guard call.name == EditImageTool.toolName else { return call.argumentsJSON }
        var arguments = ChatToolbox.parseArguments(call.argumentsJSON)
        if arguments["index"] == nil { arguments["index"] = chatImageCount }
        guard let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return call.argumentsJSON }
        return String(decoding: data, as: UTF8.self)
    }

    /// A song's name on disk when the message has none yet: by its index,
    /// with its format's extension.
    static func audioFilename(_ messageID: UUID, _ index: Int, _ data: Data) -> String {
        "\(messageID.uuidString)-audio-\(index).\(AudioCodec.format(of: data).fileExtension)"
    }

    /// An image put in (`by` 1) at, or taken out (`by` -1) from before,
    /// message `j`'s image `image`: the edit_image calls pinned to an image
    /// after it (by its place among the chat's images) follow it there.
    private func shiftPinnedEditIndices(message j: Int, image: Int, by delta: Int) {
        func counts(_ m: ChatMessage) -> Bool { (m.role == "assistant" || m.role == "user") && !m.isToolContext }
        guard counts(messages[j]) else { return }
        // 1-based place of the first image that moves.
        let first = messages[..<j].filter(counts).reduce(0) { $0 + $1.images.count } + image + 1
        for m in messages.indices {
            for k in messages[m].imageSources.indices where messages[m].imageSources[k].tool == EditImageTool.toolName {
                let arguments = ChatToolbox.parseArguments(messages[m].imageSources[k].arguments)
                guard let pinned = arguments["index"] as? Int, pinned >= first || delta < 0 && pinned == first - 1,
                      // The removed image itself: 0, nothing to edit any more (not made again).
                      let data = try? JSONSerialization.data(withJSONObject: arguments.merging(["index": pinned >= first ? pinned + delta : 0]) { $1 },
                                                             options: [.sortedKeys])
                else { continue }
                messages[m].imageSources[k].arguments = String(decoding: data, as: UTF8.self)
            }
        }
    }

    /// The image or piece of music can be made again (it has its source).
    func canRegenerateMedia(_ message: ChatMessage, _ kind: MediaKind, _ index: Int) -> Bool {
        switch kind {
        case .image:
            guard message.imageSources.count == message.images.count, message.imageSources.indices.contains(index) else { return false }
            let source = message.imageSources[index]
            // An edit of an image since removed.
            return source.tool != EditImageTool.toolName || ChatToolbox.parseArguments(source.arguments)["index"] as? Int != 0
        case .music: return message.audioSources.count == message.audios.count && message.audioSources.indices.contains(index)
        }
    }

    /// Makes one image or piece of music again -- the same tool call, a new
    /// seed -- and puts it in place of the old one. No chat model request:
    /// only the generator runs (with the chat model unloaded around it, as
    /// in a turn, when that's set).
    /// Makes another image or piece of music from the same tool call (a new
    /// seed) and puts it right after the one it came from: a variant, so
    /// the one that was there isn't lost (Remove takes either away).
    /// `tweak`: first the Creator mode draft, prefilled, to change the
    /// prompt, the model or the knobs. No chat model request: only the
    /// generator runs (the chat model unloaded around it, as in a turn).
    func regenerateMedia(messageID: UUID, kind: MediaKind, index: Int, settings baseSettings: ChatSettings,
                         server: ServerManager, tweak: Bool = false) {
        guard !isBusy, let i = messages.firstIndex(where: { $0.id == messageID }),
              canRegenerateMedia(messages[i], kind, index) else { return }
        let source = kind == .image ? messages[i].imageSources[index] : messages[i].audioSources[index]
        // The user's own Regenerate, not a model's call: runs with this
        // chat's tools off too.
        var baseline = currentSettings(baseSettings)
        baseline.toolsOff = false
        AudioPlayback.shared.stop(ifAnyOf: [messages[i]])
        errorText = nil
        let epoch = conversationEpoch
        let token = turnToken
        // Stop (cancel bumps turnToken and cancels the task) or another
        // chat opened meanwhile: the result is dropped, errors too.
        func stillCurrent() -> Bool { epoch == conversationEpoch && token == turnToken && !Task.isCancelled }
        isRunningTools = true
        toolTask = Task {
            var call = ToolCall(id: "regenerate", name: source.tool, argumentsJSON: source.arguments)
            var settings = GenerationDraft.pinning(source.model, for: call, baseline)
            var model = source.model
            if tweak, let draftKind = GenerationDraft.kind(of: call, settings) {
                guard stillCurrent() else { return }   // Stop before it started: no draft to wait on
                let draft = GenerationDraft(kind: draftKind, call: call, settings: settings)
                draft.anchor = (messageID, index)
                self.draft = draft
                let outcome = await draft.decide(countdown: 0)   // asked for: waits for Generate
                if self.draft === draft { self.draft = nil }
                guard stillCurrent(), outcome == .run else {
                    if token == turnToken { isRunningTools = false }
                    return
                }
                call = draft.editedCall
                // Read again: the draft may have waited long, settings may have changed.
                var current = currentSettings(baseSettings)
                current.toolsOff = false
                settings = draft.apply(to: GenerationDraft.pinning(source.model, for: call, current))
                model = draft.modelID
            }
            // The per-turn limits don't apply: nothing else is made meanwhile.
            toolbox.startTurn()
            // Only if the generator will really run (it may have been turned
            // off since): a refusal needs no unload, nor the "Generating…" UI.
            let runs = kind == .image
                ? imageTool.willGenerate([call], settings: settings, chatImages: chatImages)
                : musicTool.willGenerate([call], settings: settings) && musicManager.isReady(settings.musicModel)
            isGeneratingMedia = runs
            generatingKind = runs ? kind : nil
            defer {
                // Only what this run set: a turn started after a Stop keeps its own.
                if runs {
                    isGeneratingMedia = false
                    generatingKind = nil
                    mediaQueuePosition = nil
                }
                isUnloadingModelForMedia = false
                if token == turnToken { isRunningTools = false }
            }
            // Its turn in the app-wide queue, like a chat's own generation.
            var ticket: GenerationQueue.Ticket?
            if runs {
                do {
                    ticket = try await GenerationQueue.shared.acquire(
                        isCancelled: { !stillCurrent() },
                        onPosition: { [weak self] in self?.mediaQueuePosition = $0 }
                    )
                    await waitWhileGeneratorsBusy(stillCurrent, image: kind == .image, music: kind == .music)
                } catch {
                    return
                }
            }
            defer { ticket?.release() }
            guard stillCurrent() else { return }
            // Only a model that's up comes back after: a stopped server stays
            // stopped (a reload would fail with "the server isn't running").
            let unload = runs && settings.unloadModelDuringImageGen && server.canAnswer
            if unload {
                isUnloadingModelForMedia = true
                await server.unloadModel()
            }
            let variantSource = MediaSource(tool: call.name, arguments: call.argumentsJSON, model: model,
                                            madeWith: MediaSource.generatorModel(call.name, settings))
            let result = await toolbox.run(call, context: ToolContext(settings: settings, generatedImages: generatedImages, chatImages: chatImages))
            if unload {
                do { try await server.ensureModelLoaded() } catch {
                    if stillCurrent() {
                        errorText = String(format: NSLocalizedString("Failed to reload the chat model after image generation: %@", comment: ""), error.localizedDescription)
                    }
                }
            }
            guard stillCurrent(), let j = messages.firstIndex(where: { $0.id == messageID }) else { return }
            recordToolUsage(call, result, settings: settings, chatModel: nil, asToolCall: false)   // the user's, not the model's
            let at = index + 1
            let id = messages[j].id.uuidString
            switch result {
            case .generatedImage(let data, let seconds, let prompt, _) where kind == .image && messages[j].images.count >= at:
                // The names the others were saved under first (a message never
                // loaded from disk has none yet), then the variant's own.
                if messages[j].imageFilenames.count != messages[j].images.count {
                    messages[j].imageFilenames = messages[j].images.indices.map { "\(id)-\($0).png" }
                }
                shiftPinnedEditIndices(message: j, image: at, by: 1)
                messages[j].images.insert(data, at: at)
                messages[j].imageFilenames.insert("\(UUID().uuidString).png", at: at)
                if messages[j].imageDurations.count >= at { messages[j].imageDurations.insert(seconds, at: at) }
                if messages[j].imagePrompts.count >= at { messages[j].imagePrompts.insert(prompt, at: at) }
                if messages[j].imageSources.count >= at { messages[j].imageSources.insert(variantSource, at: at) }
            case .generatedAudio(let data, let seconds, let prompt, _) where kind == .music && messages[j].audios.count >= at:
                if messages[j].audioFilenames.count != messages[j].audios.count {
                    messages[j].audioFilenames = messages[j].audios.enumerated().map { Self.audioFilename(messages[j].id, $0, $1) }
                }
                // A clip's id is its index: one playing now would take the variant's.
                AudioPlayback.shared.stop(ifAnyOf: [messages[j]])
                messages[j].audios.insert(data, at: at)
                messages[j].audioFilenames.insert("\(UUID().uuidString).\(AudioCodec.format(of: data).fileExtension)", at: at)
                if messages[j].audioDurations.count >= at { messages[j].audioDurations.insert(seconds, at: at) }
                if messages[j].audioPrompts.count >= at { messages[j].audioPrompts.insert(prompt, at: at) }
                if messages[j].audioSources.count >= at { messages[j].audioSources.insert(variantSource, at: at) }
            case .text(let text), .refused(let text):
                // The tool's words to the model, without its instructions.
                errorText = text.components(separatedBy: " Do not ").first ?? text
                return
            default:
                return
            }
            hasUnsavedChanges = true
            persistCurrentSession()
        }
    }

    /// Makes a message's document again from its saved call (adr/0020,
    /// Make again): the same content laid out anew, no model asked. The
    /// new PDF replaces the card; the old file goes with the next save.
    func remakeDocument(messageID: UUID, index: Int) async {
        guard !isBusy, let session = currentSessionID, UserDefaults.standard[Pref.documentsEnabled],
              let j = messages.firstIndex(where: { $0.id == messageID }), messages[j].documents.indices.contains(index),
              let source = messages[j].documents[index].source else { return }
        let parsed = ToolArgumentParser.parse(source.arguments, schema: DocumentSpec.schema)
        // Its own content as the earlier one: a document made before a
        // check came in is made again as it was.
        guard case .success(let spec) = DocumentSpec.read(parsed.values, earlier: parsed.values["content"] as? String) else { return }
        isRemakingDocument = true
        defer { isRemakingDocument = false }
        let folder = URL(fileURLWithPath: ChatSessionStore.imagesDir(for: session), isDirectory: true)
        // Pictures only from the project the document was made in, and only
        // while the chat is still there (never another project's p1).
        let current = ChatLibraryStore.shared.library.projectContext(forChat: session)?.id
        let pictures = current != nil && current == source.project
            ? await DocumentPictures.load(for: spec.content, project: current, chat: session) : [:]
        let result = await DocumentRenderer.render(spec, source: source, pictures: pictures)
        // Another chat now, or the card gone: nothing was written.
        guard currentSessionID == session, let k = messages.firstIndex(where: { $0.id == messageID }),
              messages[k].documents.indices.contains(index) else { return }
        switch result {
        case .success(let made):
            do {
                messages[k].documents[index] = try DocumentRenderer.install(made, in: folder)
                hasUnsavedChanges = true
                persistCurrentSession()
            } catch {
                errorText = DocumentRenderer.Failure.write(error.localizedDescription).text
            }
        case .failure(let error):
            errorText = error.text
        }
    }

    /// Takes one generated image or piece of music out of a message (its
    /// file goes with the next save).
    func removeMedia(messageID: UUID, kind: MediaKind, index: Int) {
        guard !isBusy, let j = messages.firstIndex(where: { $0.id == messageID }) else { return }
        func drop<T>(_ array: inout [T]) { if array.indices.contains(index) { array.remove(at: index) } }
        // The names the rest were saved under, first: a message never loaded
        // from disk derives them from the index, which is about to shift.
        let id = messages[j].id.uuidString
        switch kind {
        case .image:
            guard messages[j].images.indices.contains(index) else { return }
            if messages[j].imageFilenames.count != messages[j].images.count {
                messages[j].imageFilenames = messages[j].images.indices.map { "\(id)-\($0).png" }
            }
            shiftPinnedEditIndices(message: j, image: index + 1, by: -1)
            drop(&messages[j].images); drop(&messages[j].imageFilenames); drop(&messages[j].imageDurations)
            drop(&messages[j].imagePrompts); drop(&messages[j].imageSources)
        case .music:
            guard messages[j].audios.indices.contains(index) else { return }
            AudioPlayback.shared.stop(ifAnyOf: [messages[j]])
            if messages[j].audioFilenames.count != messages[j].audios.count {
                messages[j].audioFilenames = messages[j].audios.enumerated().map { Self.audioFilename(messages[j].id, $0, $1) }
            }
            drop(&messages[j].audios); drop(&messages[j].audioFilenames); drop(&messages[j].audioDurations)
            drop(&messages[j].audioPrompts); drop(&messages[j].audioSources)
        }
        hasUnsavedChanges = true
        persistCurrentSession()
    }

    /// `offerTools: false` for the answer after the last allowed tool round.
    private func startAssistantResponse(port: Int, modelAlias: String, settings: ChatSettings, server: ServerManager, offerTools: Bool = true) {
        // The turn's first request: its limit on tool rounds, from the profile.
        if toolRoundsThisTurn == 0 { maxToolRoundsPerTurn = max(1, settings.toolRounds) }
        // The groups as loaded now: one loaded from the + menu while the
        // turn's start awaited the project's files counts in (adr/0020).
        var settings = settings
        settings.loadedToolGroups = loadedToolGroups
        errorText = nil
        pendingRequestContext = RequestContext(port: port, modelAlias: modelAlias, settings: settings, server: server)
        messages.append(ChatMessage(role: "assistant"))
        assistantMessageIndex = messages.count - 1

        settings.voiceMode = voiceMode
        // After voiceMode: a voice conversation turns thinking off too.
        strayThinkEndPossible = settings.thinkingStyle == .budget && settings.effectiveThinkingEffort == .off
        let body = ChatRequestBuilder.streamingBody(
            modelAlias: modelAlias, settings: settings,
            history: Array(messages.dropLast(1)),
            tools: offerTools || toolbox.keepsDeclarations ? toolbox.definitions(for: settings) : [],
            projectTools: toolbox.projectToolNames
        )
        guard let request = ChatRequestBuilder.streaming(port: port, body: body) else {
            errorText = NSLocalizedString("failed to build request", comment: "")
            return
        }
        // What the response's usage calibrates the estimate against; until
        // it comes, nothing is counted (an older count may be of a history
        // compaction or a new turn has changed since).
        countedRequest = nil
        let sentTools = offerTools || toolbox.keepsDeclarations ? toolbox.definitions(for: settings) : []
        lastSentTools = sentTools
        lastSentToolsEpoch = toolbox.declarationsEpoch
        lastRequest = SentRequest(measure: ChatRequestBuilder.measure(body), historyCount: messages.count - 1,
                                  framing: framing(modelAlias: modelAlias, settings: settings, tools: sentTools),
                                  modelPath: settings.modelPath, pinnedBytes: Self.pinnedBlockBytes(settings),
                                  unpinnedFraming: framing(modelAlias: modelAlias, settings: Self.unpinned(settings), tools: sentTools),
                                  carriesPins: !(settings.project?.pinned.isEmpty ?? true))

        decoder = SSEDecoder()
        approxCompletionTokens = 0
        usageCompletionTokens = nil
        lastTokensPerSecond = nil
        requestStats = AnswerStats.Request()
        if turnStats == nil {
            let path = settings.modelPath
            turnStats = AnswerStats(model: path.flatMap { ModelCatalog.shared.model(id: $0)?.displayName } ?? modelAlias,
                                    modelFolder: path.map { ($0 as NSString).lastPathComponent },
                                    profile: settings.profileName, contextTokens: settings.maxTokensCap)
            turnStartDate = nil
        }
        isStreaming = true
        // Another tab unloaded the model for an image: this answer waits for
        // it to come back (the server refuses requests meanwhile) instead
        // of failing. Stop / leaving the chat ends the wait.
        // Also a model the chat's own send just started (ContentView.send):
        // the message is in, the answer comes once it's loaded.
        // Also a chat model still downloading (sent during the first run's
        // download): the answer comes once it's in and started.
        // Only this chat's own model: another one downloading isn't what it waits for.
        func downloading() -> Bool {
            settings.modelPath.map(DownloadQueue.isFetching(modelPath:)) == true && !server.canAnswer
        }
        func modelAway() -> Bool {
            // Apple's model stays answerable while a picture, song or voice
            // holds the GPU (adr/0025).
            let apple = settings.modelPath == AppleSystemModel.id && server.servesAppleModel
            return !apple && (server.suspendedForImageGeneration || isAnotherChatUnloadingModel()) || server.isStarting || downloading()
        }
        guard modelAway() else { return startStreamIfModelUp(request, server: server) }
        let token = turnToken, epoch = conversationEpoch
        Task { [weak self] in
            while let self, modelAway(), token == self.turnToken, epoch == self.conversationEpoch {
                self.isWaitingForModelDownload = downloading()
                self.isWaitingForModelLoad = server.isStarting
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            self?.isWaitingForModelDownload = false
            self?.isWaitingForModelLoad = false
            guard let self, token == self.turnToken, epoch == self.conversationEpoch else { return }
            self.startStreamIfModelUp(request, server: server)
        }
    }

    /// Streams the request, or -- the model failed to start, or nothing
    /// will start it -- ends the turn with why: a request to a port nobody
    /// listens on only said "Could not connect to the server".
    private func startStreamIfModelUp(_ request: URLRequest, server: ServerManager) {
        if server.canAnswer { return startStream(request, server: server) }
        isStreaming = false
        if case .failed(let reason) = server.state {
            errorText = String(format: NSLocalizedString("The model didn't start: %@", comment: "chat: the auto-start failed"), reason)
        } else {
            errorText = NSLocalizedString("The model isn't running. Send again to start it.", comment: "chat")
        }
        dropEmptyAssistantPlaceholder()
        closeDanglingToolCalls()
        persistCurrentSession()
    }

    private func startStream(_ request: URLRequest, server: ServerManager) {
        answerStarted = false
        streamNumber += 1
        let number = streamNumber
        transport.stream(request, onResponse: { [weak self] in
            // The model server took it: no longer waiting behind another.
            self?.answerStarted = true
            self?.waitingBehind = nil
        }, onText: { [weak self] text in
            self?.answerStarted = true
            self?.waitingBehind = nil
            self?.handle(self?.decoder.feed(text) ?? [])
        }, onComplete: { [weak self] completion in
            self?.answerStarted = true
            self?.waitingBehind = nil
            self?.streamDidComplete(completion)
        })
        // Until the response starts (mlx_lm.server sends its headers once
        // generation takes the request): another request in flight means
        // this one waits for it -- said so, not just a spinner.
        let token = turnToken, epoch = conversationEpoch
        Task { [weak self] in
            // A moment first: with decode concurrency above one the server
            // takes a second request at once, and its headers come then.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            while let self, number == self.streamNumber, !self.answerStarted, self.isStreaming,
                  token == self.turnToken, epoch == self.conversationEpoch {
                let behind: WaitingBehind? = server.activeRequestCount > 1
                    ? (self.isAnotherChatStreaming() ? .anotherChat : .anotherRequest) : nil
                if behind != self.waitingBehind { self.waitingBehind = behind }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if let self, number == self.streamNumber { self.waitingBehind = nil }
        }
    }

    func cancel() {
        // Stop means quiet too: the rest isn't read (before isStreaming
        // drops, which would read it).
        SpokenAnswers.shared.stop()
        isWaitingForModelLoad = false
        isWaitingForModelDownload = false
        waitingBehind = nil
        draft?.resolve(nil)
        draft = nil
        // A call waiting on a folder prompt stops; one the user opened stays.
        if folderPrompt?.forCall == true {
            folderPrompt?.resolve(nil)
            folderPrompt = nil
        }
        transport.cancel()
        turnToken += 1
        isStreaming = false
        toolTask?.cancel()
        toolTask = nil
        isRunningTools = false
        compactionTask?.cancel()
        closeDanglingToolCalls()
        // What there is so far (the user's message, a partial answer) is
        // kept: Stop, a switch to another chat and quitting all come here.
        dropEmptyAssistantPlaceholder()
        persistCurrentSession()
    }

    /// Every tool call in the history must be answered by a tool result
    /// (OpenAI protocol): a Stop between a tool-calling response and its
    /// results would otherwise leave the next request malformed.
    private func closeDanglingToolCalls() {
        guard let idx = messages.lastIndex(where: { $0.role == "assistant" && !$0.toolCalls.isEmpty }) else { return }
        let answered = Set(messages[(idx + 1)...].compactMap(\.toolCallID))
        var insertAt = idx + 1
        while insertAt < messages.count, messages[insertAt].role == "tool" { insertAt += 1 }
        for call in messages[idx].toolCalls where !answered.contains(call.id) {
            messages.insert(ChatMessage(role: "tool", content: "Cancelled by the user.", toolCallID: call.id), at: insertAt)
            insertAt += 1
        }
    }

    /// The settings as they are *now* (a tool switched off mid-turn stops
    /// at once), for the model and the project the turn started with.
    private func currentSettings(_ start: ChatSettings) -> ChatSettings {
        guard let modelPath = start.modelPath else { return start }
        var now = ChatSettings(profile: ProfileManager.shared.resolved(for: modelPath), maxTokensCap: start.maxTokensCap)
        now.modelPath = modelPath
        now.modelSupportsVision = start.modelSupportsVision
        now.modelSupportsAudio = start.modelSupportsAudio
        now.thinkingStyle = start.thinkingStyle
        now.thinkingEffort = start.thinkingEffort
        now.modelLoops = start.modelLoops
        now.recurrentLoops = start.recurrentLoops
        now.project = start.project
        // The block the turn started with, through its tool rounds -- not
        // once a note of it was forgotten or memory turned off.
        now.memoryBlock = memorySnapshot != nil && MemoryManager.shared.isEnabled ? start.memoryBlock : nil
        // Turned off mid-turn: stops at once.
        now.folders = FolderAccessManager.shared.isEnabled ? start.folders : nil
        // Turned off mid-turn: stops at once; a temporary chat never has one.
        now.documentsSession = UserDefaults.standard[Pref.documentsEnabled] ? start.documentsSession : nil
        // As loaded now: a group load_tools just loaded applies.
        now.loadedToolGroups = loadedToolGroups
        now.mcpChat = start.mcpChat
        // As the wrench menu has them now: turned off mid-turn, stops at once.
        return withTemporaryChat(now)
    }

    // MARK: - A temporary chat's tools

    /// What the wrench menu chose in this temporary chat; nil: as a new one
    /// starts (Settings › General). Only in memory, gone with the chat.
    @Published private(set) var temporaryToolsChoice: TemporaryChatTools?

    /// This chat's own tools while it's temporary; nil for a saved chat
    /// (its profile's tools).
    var temporaryTools: TemporaryChatTools? {
        guard currentSessionID == nil else { return nil }
        return temporaryToolsChoice ?? .start(withoutTools: UserDefaults.standard[Pref.temporaryChatsWithoutTools])
    }

    func setTemporaryTools(_ tools: TemporaryChatTools) {
        guard currentSessionID == nil else { return }
        temporaryToolsChoice = tools
    }

    /// `settings` with this temporary chat's tools and, when Settings has
    /// them, its own instructions in place of the profile's system prompt
    /// (a saved chat's as they are).
    private func withTemporaryChat(_ settings: ChatSettings) -> ChatSettings {
        guard let tools = temporaryTools else { return settings }
        var settings = settings
        settings.toolsOff = tools.off
        settings.enabledTools = tools.enabledTools(profile: settings.enabledTools)
        let instructions = UserDefaults.standard[Pref.temporaryChatInstructions].trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty { settings.systemPrompt = instructions }
        return settings
    }

    private func streamDidComplete(_ completion: ChatTransport.Completion) {
        if let statusCode = completion.statusCode, completion.isHTTPError {
            pinnedRequestFailed()
            isStreaming = false
            errorText = ChatTransport.serverErrorMessage(statusCode: statusCode, body: completion.errorBody)
            dropEmptyAssistantPlaceholder()
            closeDanglingToolCalls()
            persistCurrentSession()
            return
        }
        handle(decoder.finish())
        if completion.error == nil { recordRequestStats(completion) }
        if let error = completion.error, (error as NSError).code != NSURLErrorCancelled {
            if requestStats.promptTokens == nil { pinnedRequestFailed() }
            errorText = error.localizedDescription
            dropEmptyAssistantPlaceholder()
        }
        finalizeTokensPerSecond(firstToken: completion.firstDataDate, endDate: completion.endDate)
        if completion.error != nil { closeDanglingToolCalls() }   // no follow-up: keep the history valid
        continueWithPendingToolCalls(afterError: completion.error != nil)
    }

    /// The request failed without a count (refused, or the server gone):
    /// when it carried pinned text, likely past the context with pins sized
    /// too small, and no count comes back to correct the ratio -- the
    /// failure does (PinTokenRatios.recordFailure). Nothing is shown.
    private func pinnedRequestFailed() {
        guard let request = lastRequest, request.carriesPins else { return }
        ProjectIndexer.shared.recordPinnedRequestFailed(model: request.modelPath)
    }

    /// The request that just ended, in the turn's answer details.
    private func recordRequestStats(_ completion: ChatTransport.Completion) {
        guard var stats = turnStats else { return }
        var request = requestStats
        request.time(sent: completion.startDate, firstToken: completion.firstDataDate, lastToken: completion.endDate)
        stats.requests = (stats.requests ?? []) + [request]
        if turnStartDate == nil { turnStartDate = completion.startDate }
        stats.totalSeconds = turnStartDate.map { completion.endDate.timeIntervalSince($0) }
        stats.date = completion.endDate
        turnStats = stats
    }

    // MARK: - Usage statistics

    /// One use for the opted-in statistics (adr/0015), with the model's
    /// family. A temporary chat counts nothing, not even a number.
    private func recordUsage(_ feature: TelemetryFeature, model: String?) {
        guard currentSessionID != nil else { return }
        UsageTelemetry.shared.record(feature, model: model)
    }

    /// A tool that ran (not a refusal, an unknown tool or one this chat
    /// doesn't offer, which answer in text): a tool call, when the model
    /// made it, and the image or song it made.
    private func recordToolUsage(_ call: ToolCall, _ result: ToolResult, settings: ChatSettings, chatModel: String?, asToolCall: Bool) {
        if case .refused = result { return }
        guard toolbox.tools.contains(where: { $0.name == call.name && $0.isOffered(settings) }) else { return }
        if asToolCall { recordUsage(.toolCalls, model: chatModel) }
        switch result {
        case .generatedImage:
            let edit = call.name == EditImageTool.toolName
            let model = edit ? settings.imageEditModel : settings.imageGenModel
            recordUsage(edit ? .imageEdit : .imageGenerate, model: model?.hfRepo)
        case .generatedAudio:
            recordUsage(.music, model: settings.musicModel.hfRepo)
        default:
            break
        }
    }

    /// A failed request leaves the assistant message that was appended up
    /// front with nothing in it -- remove it rather than leaving a blank
    /// bubble that looks like a hung response.
    private func dropEmptyAssistantPlaceholder() {
        guard let idx = assistantMessageIndex, idx < messages.count else { return }
        let msg = messages[idx]
        if msg.role == "assistant", msg.content.isEmpty, msg.reasoning.isEmpty,
           msg.toolCalls.isEmpty, msg.images.isEmpty {
            messages.remove(at: idx)
            assistantMessageIndex = nil
        }
    }

    /// If the response that just finished streaming carried one or more
    /// tool calls, runs them and sends their results back as a follow-up
    /// request so the model can react -- otherwise this turn is done.
    /// Decided synchronously, in the same main-actor turn the stream ended
    /// in: the turn stays "in progress" (isStreaming) until the tool round
    /// has taken over, so Send/Stop don't flicker between rounds and a Stop
    /// in that gap (see cancel(), turnToken) stops the round.
    private func continueWithPendingToolCalls(afterError: Bool) {
        guard !afterError, let idx = assistantMessageIndex, idx < messages.count,
              !messages[idx].toolCalls.isEmpty, let context = pendingRequestContext else {
            isStreaming = false
            if !afterError, errorText == nil, let idx = assistantMessageIndex, idx < messages.count,
               messages[idx].role == "assistant", !messages[idx].content.isEmpty || !messages[idx].images.isEmpty {
                // An LLM text answer: how it was made, for its info popover.
                if !messages[idx].content.isEmpty, messages[idx].toolCalls.isEmpty, let stats = turnStats {
                    messages[idx].answerStats = stats
                }
                // An answer that came through: what the review prompt counts.
                ReviewPrompter.shared.recordAnswer()
                recordUsage(.chat, model: pendingRequestContext?.settings.modelPath)
            }
            // After an error too: the history is valid (dangling tool calls
            // closed), and the user's message must not be lost.
            turnStats = nil
            persistCurrentSession()
            return
        }
        let toolCalls = messages[idx].toolCalls
        if var stats = turnStats {
            stats.toolCalls = (stats.toolCalls ?? 0) + toolCalls.count
            turnStats = stats
        }
        let token = turnToken
        isRunningTools = true   // set before isStreaming drops: never an idle gap
        toolTask = Task {
            defer { if token == self.turnToken { self.isRunningTools = false } }
            guard token == self.turnToken else { return }
            await self.executeToolCalls(toolCalls, sourceIndex: idx, context: context, token: token)
        }
    }

    /// Images generated in this conversation, oldest first (view_image).
    private var generatedImages: [(data: Data, prompt: String)] {
        messages.filter { $0.role == "assistant" }.flatMap { msg in
            msg.images.enumerated().map { (data: $1, prompt: msg.imagePrompts[safe: $0] ?? "") }
        }
    }

    /// Every image in this conversation, attached or generated, oldest
    /// first (edit_image). Not the copies view_image put in front of the
    /// model.
    private var chatImages: [(data: Data, prompt: String)] {
        messages.filter { ($0.role == "assistant" || $0.role == "user") && !$0.isToolContext }.flatMap { msg in
            msg.images.enumerated().map { (data: $1, prompt: msg.role == "user" ? "attached by the user" : msg.imagePrompts[safe: $0] ?? "") }
        }
    }

    /// The documents made in this conversation with their calls, oldest
    /// first (make_document's changes).
    private var chatDocuments: [(title: String, arguments: String)] {
        messages.flatMap { msg in msg.documents.compactMap { d in d.source.map { (title: d.title, arguments: $0.arguments) } } }
    }

    /// A call's name and arguments, the keys sorted (the same request
    /// written in another order is the same call).
    static func repeatKey(_ call: ToolCall) -> String {
        guard let data = call.argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let canonical = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return call.name + "|" + call.argumentsJSON
        }
        return call.name + "|" + String(decoding: canonical, as: UTF8.self)
    }

    private func executeToolCalls(_ calls: [ToolCall], sourceIndex: Int, context: RequestContext, token: Int) async {
        // Read once, before anything acts on them: the declared tool names
        // and the arguments as the tools expect them (a fenced or
        // single-quoted object, an alias, "5" for 5...), so the generator
        // checks, drafts and saved sources see what will run.
        var toolCalls = calls.map(toolbox.prepare)
        // Captured before the first suspension: a conversation switch or a
        // Stop during any await below ends this round.
        let epoch = conversationEpoch
        func stillCurrent() -> Bool { epoch == conversationEpoch && token == turnToken && !Task.isCancelled }

        // Tool calls in the answer that was requested *without* tools (the
        // model repeating them from history): refused, the turn ends.
        if toolRoundsThisTurn >= maxToolRoundsPerTurn {
            for call in toolCalls {
                toolbox.recordRefusal(call)
                var refusal = ChatMessage(role: "tool", content: "Not run: tool limit for this message reached.", toolCallID: call.id)
                refusal.isRefusal = true
                messages.append(refusal)
            }
            // Only when the turn gave the user nothing: calls repeated after
            // the image, song or answer was already there are just dropped.
            if !turnProducedSomething {
                errorText = String(format: NSLocalizedString("Stopped: the model kept calling tools (%lld rounds in one turn).", comment: ""), maxToolRoundsPerTurn)
            }
            isRunningTools = false
            isStreaming = false
            persistCurrentSession()
            return
        }

        var settings = currentSettings(context.settings)
        // The trust barrier (adr/0012), per call and before anything below:
        // beside a project call, or after file text came back this turn, the
        // network and generator calls are refused -- no draft, no queue
        // ticket, no unload for them.
        // Tools off in this temporary chat: every call is refused the same
        // way -- no draft, no queue ticket, no unload -- and pruned from the
        // history once tools are back.
        let untrusted = settings.toolsOff ? Set(toolCalls.map(\.id))
            : toolbox.trustRefusals(Array(toolCalls.prefix(maxToolCallsPerRound)), settings: settings)
        // Arguments that couldn't be read (toolbox.understood, below): run
        // answers with the error; no generator gets ready for them. Asked of
        // each call, not by id: a repeated id mustn't take a readable
        // generator call's preflight away while it still runs.

        // Creator mode: each image or song asked for is first an editable
        // draft (prompt, model, knobs), going ahead by itself after the
        // countdown unless the user touches it -- before the queue and the
        // chat model's unload, which the user's editing mustn't hold.
        var drafts: [String: GenerationDraft] = [:]
        var skipped: Set<String> = []
        if settings.creatorMode {
            isStreaming = false
            for (i, call) in toolCalls.enumerated() {
                guard i < maxToolCallsPerRound, !untrusted.contains(call.id), toolbox.understood(call), let kind = GenerationDraft.kind(of: call, settings),
                      kind == .music ? musicTool.willGenerate([call], settings: settings) && musicManager.isReady(settings.musicModel)
                                     : imageTool.willGenerate([call], settings: settings, chatImages: chatImages)
                else { continue }
                let draft = GenerationDraft(kind: kind, call: call, settings: settings)
                self.draft = draft
                let outcome = await draft.decide(countdown: settings.creatorCountdown)
                if self.draft === draft { self.draft = nil }
                guard stillCurrent(), let outcome else { return }   // Stop / another chat: cancel() tidied up
                if outcome == .skip {
                    skipped.insert(call.id)
                } else {
                    toolCalls[i] = draft.editedCall
                    drafts[call.id] = draft
                }
            }
        }
        // Read again: a draft may have waited long, settings may have changed.
        settings = currentSettings(context.settings)
        /// A call's settings: the models its draft chose.
        func settingsFor(_ call: ToolCall, _ base: ChatSettings) -> ChatSettings {
            drafts[call.id].map { $0.apply(to: base) } ?? base
        }

        // Images and music alike: either generator takes most of this
        // Mac's memory, so neither runs beside the other.
        let images = chatImages
        // Past the per-response cap a call isn't run: it mustn't queue or unload either.
        let running = toolCalls.prefix(maxToolCallsPerRound).filter { !skipped.contains($0.id) && !untrusted.contains($0.id) && toolbox.understood($0) }
        let wantsImage = running.contains { imageTool.willGenerate([$0], settings: settingsFor($0, settings), chatImages: images) }
        let wantsMusic = running.contains {
            let s = settingsFor($0, settings)
            return musicTool.willGenerate([$0], settings: s) && musicManager.isReady(s.musicModel)
        }
        let willActuallyGenerate = wantsImage || wantsMusic
        // Only when a generator will actually run -- a refused call
        // shouldn't flash the "Generating…" UI / pulse.
        isGeneratingMedia = willActuallyGenerate
        generatingKind = willActuallyGenerate ? (wantsMusic && !wantsImage ? .music : .image) : nil
        isStreaming = false
        defer { isGeneratingMedia = false; generatingKind = nil; mediaQueuePosition = nil }

        // One generator at a time, app-wide: another chat's image or song
        // first, then this one (waiting shows in the chat), rather than a
        // refusal. Stop or leaving the chat takes it out of the queue.
        var ticket: GenerationQueue.Ticket?
        if willActuallyGenerate {
            do {
                ticket = try await GenerationQueue.shared.acquire(
                    isCancelled: { !stillCurrent() },
                    onPosition: { [weak self] in self?.mediaQueuePosition = $0 }
                )
                // A Settings download holds a generator too: its turn waits for that.
                await waitWhileGeneratorsBusy(stillCurrent, image: wantsImage, music: wantsMusic)
            } catch {
                return   // Stop / another chat: cancel() and the reset tidy up
            }
            // Before the release's defer below: handed back here, or the
            // queue would stay taken for good.
            guard stillCurrent() else {
                ticket?.release()
                return
            }
        }
        // After the model's reload below (defers run last-in first-out, and
        // this one is declared before the reload's code runs): the next in
        // line starts from a loaded model, as it expects.
        defer { ticket?.release() }

        // A diffusion model's own peak memory can rival or exceed a loaded
        // chat model's (Z-Image Turbo alone peaked near 25 GB on a 24 GB
        // Mac), so the chat model is unloaded first and reloaded after,
        // unless the user has said their Mac fits both.
        let shouldUnload = settings.unloadModelDuringImageGen && willActuallyGenerate
        if shouldUnload {
            isUnloadingModelForMedia = true
            await context.server.unloadModel()
        }
        defer { isUnloadingModelForMedia = false }

        var pendingModelImages: [Data] = []
        for (i, call) in toolCalls.enumerated() {
            guard stillCurrent() else { break }
            guard i < maxToolCallsPerRound else {
                toolbox.recordRefusal(call)
                var note = ChatMessage(
                    role: "tool", content: "Not run: at most \(maxToolCallsPerRound) tool calls per response.",
                    toolCallID: call.id
                )
                // With tools off it's refused like the others in the round,
                // and pruned with them once tools are back.
                note.isRefusal = settings.toolsOff
                messages.append(note)
                continue
            }
            if skipped.contains(call.id) {
                toolbox.recordRefusal(call)
                var note = ChatMessage(role: "tool", content: "Not run: the user chose not to make this. Don't call it again "
                                       + "for this request; answer in text.", toolCallID: call.id)
                note.isRefusal = true
                messages.append(note)
                continue
            }
            if untrusted.contains(call.id) {
                let text = settings.toolsOff ? ChatToolbox.toolsOffText : toolbox.trustRefusalText(call, settings: settings)
                toolbox.recordRefusal(call)
                var refusal = ChatMessage(role: "tool", content: text, toolCallID: call.id)
                refusal.isRefusal = true
                messages.append(refusal)
                continue
            }
            // The same call as earlier in this turn (not a generator: a new
            // image or song for the same request is a real ask).
            let repeatKey = Self.repeatKey(call)
            // With the call's own settings (an edited draft's).
            let generates = call.name == MusicToolRunner.toolName
                || ImageToolRunner.runsGenerator(call.name, settingsFor(call, currentSettings(context.settings)))
            if !generates, let earlier = turnCallResults[repeatKey] {
                toolbox.recordRefusal(call)
                var note = ChatMessage(role: "tool", content: "Not run again: this exact call already ran in this turn and answered:\n"
                                       + String(earlier.prefix(1200))
                                       + "\nDon't repeat it. Act on that answer (change what it says to change) or tell the user.",
                                       toolCallID: call.id)
                note.isRefusal = true
                messages.append(note)
                continue
            }
            settings = settingsFor(call, currentSettings(context.settings))
            if willActuallyGenerate, call.name == MusicToolRunner.toolName {
                generatingKind = .music
            } else if willActuallyGenerate, ImageToolRunner.runsGenerator(call.name, settings) {
                generatingKind = .image
            }
            let source = MediaSource(tool: call.name, arguments: Self.pinnedArguments(call, chatImageCount: chatImages.count),
                                     model: drafts[call.id]?.modelID, madeWith: MediaSource.generatorModel(call.name, settings))
            var toolContext = ToolContext(settings: settings, generatedImages: generatedImages, chatImages: chatImages, chat: currentSessionID)
            toolContext.chatDocuments = chatDocuments
            let chatID = folderChatID
            toolContext.askFolderAccess = { [weak self] request in await self?.askFolderAccess(request, chatID: chatID, token: token) }
            toolContext.askMCP = { [weak self] request in await self?.askMCP(request, chatID: chatID, token: token) }
            if toolbox.budgetedToolNames.contains(call.name) {
                // What the next request has room for now, the results before
                // this one counted: the tool sizes its answer to it.
                toolContext.projectTextBytes = ProjectTextBudget.allowance(
                    contextTokens: settings.maxTokensCap, requestTokens: requestTokenEstimate(context, settings),
                    maxTokens: settings.maxTokens).map(ProjectTextBudget.bytes(forTokens:)) ?? 0
            }
            let result = await toolbox.run(call, context: toolContext)
            // Stopped while an MCP call ran: its line stays, outcome and all
            // (a send may have happened: adr/0027) -- in this chat only.
            if !stillCurrent() {
                if case .mcp(let record, _, _) = result, epoch == conversationEpoch, sourceIndex < messages.count {
                    messages[sourceIndex].mcpCalls.append(record)
                    hasUnsavedChanges = true
                    persistCurrentSession()
                }
                break
            }
            // A proposal went to the chat's plan: its card shows it.
            if call.name == FolderTools.changeName { refreshFolderPlan() }
            recordToolUsage(call, result, settings: settings, chatModel: context.settings.modelPath, asToolCall: true)
            // A new image or song changes what other tools would answer
            // (view_image "no image yet"): earlier answers are stale.
            if generates { turnCallResults.removeAll() }
            switch result {
            case .text(let text):
                turnCallResults[repeatKey] = text
                messages.append(ChatMessage(role: "tool", content: text, toolCallID: call.id))
            case .refused(let text):
                turnCallResults[repeatKey] = text
                var refusal = ChatMessage(role: "tool", content: text, toolCallID: call.id)
                refusal.isRefusal = true
                messages.append(refusal)
            case .imageForModel(let data, let text):
                messages.append(ChatMessage(role: "tool", content: text, toolCallID: call.id))
                pendingModelImages.append(data)
            case .mcp(let record, let text, let refused):
                // Its line under the answer, saved with it (adr/0027).
                if sourceIndex < messages.count { messages[sourceIndex].mcpCalls.append(record) }
                turnCallResults[repeatKey] = text
                var answer = ChatMessage(role: "tool", content: text, toolCallID: call.id)
                answer.isRefusal = refused
                messages.append(answer)
            case .projectText(let output):
                // Fitted into what the next request has room for, measured
                // with the results before it.
                let fitted = toolbox.fitProjectResult(output, tool: call.name, requestTokens: requestTokenEstimate(context, settings),
                                                      settings: settings)
                var result = ChatMessage(role: "tool", content: fitted.text, toolCallID: call.id)
                result.returnedCitations = fitted.returned
                messages.append(result)
            case .generatedImage(let data, let seconds, let prompt, let text):
                if sourceIndex < messages.count {
                    messages[sourceIndex].images.append(data)
                    messages[sourceIndex].imageDurations.append(seconds)
                    messages[sourceIndex].imagePrompts.append(prompt)
                    // Aligned, or none: an older message's images have no source.
                    if messages[sourceIndex].imageSources.count == messages[sourceIndex].images.count - 1 {
                        messages[sourceIndex].imageSources.append(source)
                    }
                }
                messages.append(ChatMessage(role: "tool", content: text, toolCallID: call.id))
            case .loadedTools(let group, let pending, let text):
                if pending {
                    // Kept with the chat: reopened later, it still loads at
                    // the user's next message.
                    if !loadedToolGroups.contains(group), pendingToolGroups.insert(group).inserted { hasUnsavedChanges = true }
                } else if !loadedToolGroups.contains(group) {
                    loadedToolGroups.insert(group)
                    toolbox.toolGroupsChanged()
                    hasUnsavedChanges = true
                    // "Call load_tools first" answers are stale now.
                    turnCallResults.removeAll()
                }
                messages.append(ChatMessage(role: "tool", content: text, toolCallID: call.id))
            case .generatedDocument(let made, let text):
                // Written into the chat's folder in the same step as the card
                // goes in: no save can sweep it in between.
                var answer = text
                if sourceIndex < messages.count, let session = currentSessionID {
                    do {
                        let folder = URL(fileURLWithPath: ChatSessionStore.imagesDir(for: session), isDirectory: true)
                        messages[sourceIndex].documents.append(try DocumentRenderer.install(made, in: folder))
                    } catch {
                        answer = "\(MakeDocumentTool.toolName): the PDF couldn't be saved (\(error.localizedDescription)). Tell the user."
                    }
                }
                messages.append(ChatMessage(role: "tool", content: answer, toolCallID: call.id))
            case .generatedAudio(let data, let seconds, let prompt, let text):
                if sourceIndex < messages.count {
                    messages[sourceIndex].audios.append(data)
                    messages[sourceIndex].audioDurations.append(seconds)
                    messages[sourceIndex].audioPrompts.append(prompt)
                    if messages[sourceIndex].audioSources.count == messages[sourceIndex].audios.count - 1 {
                        messages[sourceIndex].audioSources.append(source)
                    }
                }
                messages.append(ChatMessage(role: "tool", content: text, toolCallID: call.id))
            }
        }

        // Images a tool put in front of the model (view_image) follow the
        // tool results as one hidden user message: tool results are text.
        if stillCurrent(), !pendingModelImages.isEmpty {
            messages.append(ChatMessage(
                role: "user", content: "(The image(s) you asked to look at.)",
                images: pendingModelImages, isToolContext: true
            ))
        }

        // Reload even after a Stop or a conversation switch -- the chat
        // model is needed either way.
        if shouldUnload {
            do {
                try await context.server.ensureModelLoaded()
            } catch {
                errorText = String(format: NSLocalizedString("Failed to reload the chat model after image generation: %@", comment: ""), error.localizedDescription)
                persistCurrentSession()   // the generated image is kept
                return
            }
        }

        // ...but never send the old conversation's (or a stopped turn's)
        // follow-up request.
        guard stillCurrent() else { return }
        toolRoundsThisTurn += 1
        // The last allowed round's answer is requested without tools, so the
        // turn ends with a reply instead of an error -- or, in a turn that
        // keeps its list, with it (the prefix the server has cached); calls
        // in that answer are refused either way.
        let offerTools = toolRoundsThisTurn < maxToolRoundsPerTurn
        isRunningTools = false
        startAssistantResponse(
            port: context.port, modelAlias: context.modelAlias, settings: currentSettings(context.settings),
            server: context.server, offerTools: offerTools
        )
    }

    /// The next request's prompt tokens as it would be sent now: the whole
    /// history so far, with the tools it would declare. In a tool round it
    /// grew from the request the server just counted: that count, plus the
    /// messages since (the call, the results so far) and any growth of the
    /// rest, at the estimator's conservative ratio.
    private func requestTokenEstimate(_ context: RequestContext, _ settings: ChatSettings) -> Int {
        if let counted = countedTokenEstimate(context, settings) { return counted }
        var settings = settings
        settings.voiceMode = voiceMode
        let body = ChatRequestBuilder.streamingBody(modelAlias: context.modelAlias, settings: settings, history: messages,
                                                    tools: toolbox.definitions(for: settings), projectTools: toolbox.projectToolNames)
        return tokenEstimator.estimate(ChatRequestBuilder.measure(body))
    }

    /// The estimate from the server's count of the last request, when it
    /// covers this one (the same framing, the history only grown); nil
    /// otherwise. A changed system prompt or profile (read again mid-turn)
    /// or a new declaration isn't covered.
    /// `unpinned`: `settings` has no pinned block, matched against the
    /// counted request's framing without its own.
    private func countedTokenEstimate(_ context: RequestContext, _ settings: ChatSettings, unpinned: Bool = false) -> Int? {
        guard let counted = countedRequest, counted.historyCount <= messages.count else { return nil }
        let framing = framing(modelAlias: context.modelAlias, settings: settings, tools: toolbox.definitions(for: settings))
        guard framing.isCovered(by: unpinned ? counted.unpinnedFraming : counted.framing) else { return nil }
        let added = ChatRequestBuilder.measure(["messages": messages[counted.historyCount...].map { ChatRequestBuilder.serialize(message: $0) }])
        return tokenEstimator.estimate(countedPlus: added)
    }

    /// The settings without pinned files or their notes.
    private static func unpinned(_ settings: ChatSettings) -> ChatSettings {
        var s = settings
        s.project?.pinned = []
        s.project?.pinnedLeftOut = []
        return s
    }

    /// The bytes of the pinned block the system prompt carries (its files
    /// and notes), as `measure` counts them.
    private static func pinnedBlockBytes(_ settings: ChatSettings) -> Int {
        guard let p = settings.project else { return 0 }
        return PinnedFiles.jsonBytes(PinnedFiles.block(p.pinned, notes: p.pinnedLeftOut))
    }

    /// A request without its history's messages, serialized. The system
    /// prompt as with tools declared (the tool-use rule then joins it).
    private func framing(modelAlias: String, settings: ChatSettings, tools: [[String: Any]]) -> Framing {
        func data(_ value: Any) -> Data { (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data() }
        var settings = settings
        settings.voiceMode = voiceMode
        var base = ChatRequestBuilder.streamingBody(modelAlias: modelAlias, settings: settings, history: [], tools: tools)
        base["tools"] = nil
        var byName: [String: Data] = [:]
        for tool in tools {
            byName[(tool["function"] as? [String: Any])?["name"] as? String ?? ""] = data(tool)
        }
        return Framing(base: data(base), tools: byName)
    }

    /// From the first token (the first "data:" line, not a prefill
    /// keepalive), as the answer's details measure it.
    private func finalizeTokensPerSecond(firstToken: Date?, endDate: Date) {
        guard let start = firstToken else { return }
        let elapsed = endDate.timeIntervalSince(start)
        // Sub-50ms is measurement noise (SSE framing, a one-word reply),
        // not a real generation rate -- dividing by it is what produced
        // the nonsense "cosmos" numbers.
        guard elapsed > 0.05 else { return }
        // Prefer the server's real completion_tokens (from the final
        // stream_options.include_usage chunk) over the word-count proxy --
        // this is only an approximation when the server doesn't send usage.
        let tokenCount = usageCompletionTokens ?? approxCompletionTokens
        guard tokenCount > 0 else { return }
        lastTokensPerSecond = Double(tokenCount) / elapsed
    }

    private func handle(_ events: [SSEEvent]) {
        for event in events {
            switch event {
            case .reasoning(let text):
                appendToAssistant(reasoning: text)
                approxCompletionTokens += Self.approxTokens(text)
            case .content(let text):
                appendToAssistant(content: text)
                approxCompletionTokens += Self.approxTokens(text)
            case .image(let data):
                appendToAssistant(image: data)
            case .toolCall(let id, let name, let argumentsJSON):
                appendToAssistant(toolCall: ToolCall(id: id, name: name, argumentsJSON: argumentsJSON))
            case .error(let message):
                // Failed mid-answer: shown, not taken for a finished answer.
                errorText = message
            case .usage(let completionTokens, let promptTokens, let cachedTokens, let reasoningTokens):
                usageCompletionTokens = completionTokens
                requestStats.completionTokens = completionTokens
                requestStats.promptTokens = promptTokens
                requestStats.cachedTokens = cachedTokens
                requestStats.reasoningTokens = reasoningTokens
                if let promptTokens { toolbox.keepDeclarations(lastSentTools, promptTokens: promptTokens, epoch: lastSentToolsEpoch) }
                if let promptTokens, let request = lastRequest {
                    countedRequest = tokenEstimator.calibrate(request.measure, promptTokens: promptTokens) ? request : nil
                    ProjectIndexer.shared.recordPromptTokens(model: request.modelPath, request.measure, promptTokens: promptTokens,
                                                             carriedPins: request.carriesPins)
                }
            }
        }
    }

    /// Word-count proxy for tok/s, used only if the server never sends a
    /// real usage.completion_tokens (see finalizeTokensPerSecond).
    private static func approxTokens(_ text: String) -> Int {
        max(1, text.split(whereSeparator: { $0.isWhitespace }).count)
    }

    /// Voice conversation barge-in (adr/0031): the last answer keeps only
    /// the sentences the user heard, marked as cut, so the model never
    /// "remembers" saying what nobody heard.
    /// What `takeBackUnansweredTurn` took out, to put back if the turn
    /// it was merged into can't be sent.
    struct TakenBack {
        let text: String
        fileprivate let index: Int
        fileprivate let removed: [ChatMessage]
    }

    /// A voice turn the user went on with before any of the answer was
    /// heard (adr/0031): the answer so far (no tool calls, no media) and the
    /// user's message come out, and the message's text comes back to be
    /// sent again together with what they added (a recording of it is
    /// dropped). Nil when the last turn isn't like that; nothing changes then.
    func takeBackUnansweredTurn() -> TakenBack? {
        guard !isBusy, var idx = messages.indices.last else { return nil }
        if messages[idx].role == "assistant" {
            let a = messages[idx]
            guard a.toolCalls.isEmpty, !a.hasMedia, idx > 0 else { return nil }
            idx -= 1
        }
        let user = messages[idx]
        guard user.role == "user", user.images.isEmpty, user.documents.isEmpty, user.shared.isEmpty,
              !user.content.isEmpty else { return nil }
        let removed = Array(messages[idx...])
        messages.removeSubrange(idx...)
        assistantMessageIndex = nil
        persistCurrentSession()
        return TakenBack(text: user.content, index: idx, removed: removed)
    }

    func restore(_ back: TakenBack) {
        guard !isBusy, back.index == messages.count else { return }
        messages.append(contentsOf: back.removed)
        persistCurrentSession()
    }

    func cutLastAnswer(toSpoken heard: [String]) {
        guard let idx = messages.lastIndex(where: { $0.role == "assistant" && $0.toolCalls.isEmpty }) else { return }
        let kept = heard.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        messages[idx].content = kept.isEmpty ? "…" : kept + " …"
    }

    private func appendToAssistant(content: String) {
        guard let idx = assistantMessageIndex, idx < messages.count else { return }
        // A short draft before a stray </think> (StrayThinkEnd), once per
        // answer and only with thinking off: into the thought process; the
        // answer is what follows, and reading aloud starts over with it. The
        // tag is one token, so it comes whole in a delta.
        if strayThinkEndPossible, messages[idx].reasoning.isEmpty,
           let split = StrayThinkEnd.split(sofar: messages[idx].content, delta: content) {
            strayThinkEndPossible = false
            messages[idx].reasoning = split.draft
            messages[idx].content = split.answer
            SpokenAnswers.shared.restartStream(client: ObjectIdentifier(self), messageID: messages[idx].id)
            SpokenAnswers.shared.streamed(client: ObjectIdentifier(self), messageID: messages[idx].id, delta: split.answer)
            return
        }
        messages[idx].content += content
        SpokenAnswers.shared.streamed(client: ObjectIdentifier(self), messageID: messages[idx].id, delta: content)
    }

    private func appendToAssistant(reasoning: String) {
        guard let idx = assistantMessageIndex, idx < messages.count else { return }
        messages[idx].reasoning += reasoning
    }

    private func appendToAssistant(image: Data) {
        guard let idx = assistantMessageIndex, idx < messages.count else { return }
        messages[idx].images.append(image)
    }

    private func appendToAssistant(toolCall: ToolCall) {
        guard let idx = assistantMessageIndex, idx < messages.count else { return }
        messages[idx].toolCalls.append(toolCall)
    }
}
