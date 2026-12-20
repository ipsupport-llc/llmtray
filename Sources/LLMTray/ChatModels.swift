import Foundation
import LLMTrayCore

struct ToolCall: Equatable {
    var id: String
    var name: String
    var argumentsJSON: String
}

/// The tool call a generated image or piece of music came from: what
/// Regenerate runs again (a new seed, the same request).
struct MediaSource: Codable, Equatable {
    var tool: String
    var arguments: String
    /// The model a Creator mode draft chose for it (a rawValue), so that
    /// making it again uses that one, not whatever the profile has now.
    var model: String? = nil
    /// The model that made it (a rawValue), whoever chose it -- for the
    /// (i) under it; `model` only pins one a draft chose.
    var madeWith: String? = nil

    /// The model that made it, as Settings names it (a chat saved before
    /// madeWith: the model a draft pinned, if any).
    var madeWithName: String? {
        (madeWith ?? model).flatMap { ImageGenModel(rawValue: $0)?.displayName ?? MusicModel(rawValue: $0)?.displayName }
    }

    /// The model a generator call runs with these settings (a rawValue).
    static func generatorModel(_ tool: String, _ settings: ChatSettings) -> String? {
        switch tool {
        case ImageToolRunner.toolName: return settings.imageGenModel.rawValue
        case EditImageTool.toolName: return settings.imageEditModel?.rawValue
        case MusicToolRunner.toolName: return settings.musicModel.rawValue
        default: return nil
        }
    }
}

/// The call a document came from (adr/0020): what Make again renders
/// again, and the project its pictures belong to.
struct DocumentSource: Codable, Equatable {
    var arguments: String
    var project: UUID?
}

/// A document a message made: metadata only -- the PDF (it can be 50 MB) and
/// its thumbnail are files in the chat's folder, read only to show, open,
/// save or share them.
struct DocumentRef: Codable, Equatable, Identifiable {
    var id: UUID
    /// The PDF's name in the chat's folder.
    var filename: String
    var thumbnail: String?
    var title: String
    var pages: Int
    var source: DocumentSource?
}

struct ChatMessage: Identifiable, Equatable {
    /// An image, a song or a document: what a save keeps a content-less
    /// message for, compaction stops before, and a turn counts as made.
    var hasMedia: Bool { !images.isEmpty || !audios.isEmpty || !documents.isEmpty || !shared.isEmpty }

    let id = UUID()
    var role: String   // "user" | "assistant" | "tool"
    var content: String = ""
    var reasoning: String = ""
    // Decoded image bytes from an OpenAI-shaped content-array delta
    // (type: "image_url", image_url: {url: "data:image/...;base64,..."})
    // OR appended directly once a generate_image tool call finishes (see
    // ChatClient.executeToolCalls). Held only in memory for as long as
    // this message exists -- never written to disk, so nothing needs
    // cleaning up when the chat is cleared or the app quits.
    var images: [Data] = []
    // Wall-clock seconds each entry in `images` took to generate, same
    // index alignment -- shown as a small caption under the image (a
    // rough per-image benchmark), and persisted alongside it (see
    // PersistedMessage.imageDurations).
    var imageDurations: [Double] = []
    // The generate_image prompt behind each entry in `images`, same index
    // alignment -- used to give the Save panel a filename derived from
    // what was actually asked for instead of a generic "image.png".
    var imagePrompts: [String] = []
    // Generated music (.m4a AAC bytes; WAV for songs made before), shown as players: in memory, and
    // persisted like images (a temporary chat's never touch disk). Same
    // index alignment for the three arrays after it.
    var audios: [Data] = []
    var audioPrompts: [String] = []
    // Wall-clock seconds each took to generate.
    var audioDurations: [Double] = []
    var audioFilenames: [String] = []
    // Same index alignment as images / audios; empty for ones from before
    // Regenerate existed (or a user's attachment).
    var imageSources: [MediaSource] = []
    var audioSources: [MediaSource] = []
    // Documents it made (make_document): metadata, the files beside the
    // images (adr/0020).
    var documents: [DocumentRef] = []
    // Present on an assistant message that called one or more tools --
    // resent verbatim in the next request's message history, per the
    // OpenAI tool-calling protocol.
    var toolCalls: [ToolCall] = []
    // Present on a "tool" role message: which call (by id) this is the
    // result of. "tool" messages are protocol plumbing for the model, not
    // shown as their own chat bubble (see ContentView's chatArea).
    var toolCallID: String?
    // True for the single synthetic message compactSession() splices in
    // to replace a run of older messages -- styled distinctly in
    // chatBubble so it reads as "the app summarized this," not something
    // the assistant actually said.
    var isSummary: Bool = false
    // A message the app adds for the model only -- an image view_image put
    // in front of it. Not shown as a bubble, not saved with the session.
    var isToolContext: Bool = false
    // A user message: the files added to the chat's project since the
    // message before it (ProjectFilesNote) -- told to the model with it,
    // shown under the bubble, saved with it.
    var projectFilesAdded: [String] = []
    /// A user message: windows, the screen or browser tabs shown with it
    /// (adr/0030) -- their text told to the model with it, chips on the
    /// bubble, saved with it.
    var shared: [SharedContext] = []
    /// The MCP calls behind this answer (adr/0027), one line each under it.
    var mcpCalls: [MCPCallRecord] = []
    // A "tool" result refusing a call (see ToolResult.refused): left out of
    // the history of later turns. Not saved (tool messages never are).
    var isRefusal: Bool = false
    // Credits of the data an answer's tools used (their results' "source",
    // e.g. ExchangeRate-API's required one). Saved with the session, where
    // the tool messages they come from aren't.
    var sources: [String] = []
    // The files a loaded session's images came from, same order: saved
    // again under these names (not the message's new id).
    var imageFilenames: [String] = []
    // An answer's citations as it was saved (see citationsByAnswer): its
    // turn's tool messages, where they come from, aren't saved.
    var citations: [Citation] = []
    // A project tool's result: the pages it showed the model, what the
    // turn's answer may cite. In memory only, like the tool message. On a
    // user message: the pages its turn's requests carry pinned.
    var returnedCitations: [Citation] = []
    // How an LLM text answer was made (its info popover): the turn's
    // requests, set when the turn ends. Saved with the session.
    var answerStats: AnswerStats?
    // A user message's number in its chat, assigned once and saved: what
    // memory's watermark and evidence point at (adr/0024). nil for others.
    var seq: Int?
    // When a user message was sent: its evidence's date (adr/0024). nil
    // for others and for ones from before.
    var sentAt: Date?
    // The model a user message was sent to (its path): the one that reads
    // it for memory by default (adr/0024). nil for others and older ones.
    var modelPath: String?
}

extension ChatMessage {
    /// Each answer's credits: the "source" of the tool results of its turn
    /// (collected up to the answer that ends it), plus any it was saved with.
    static func sourcesByAnswer(_ messages: [ChatMessage]) -> [UUID: [String]] {
        var pending: [String] = []
        var out: [UUID: [String]] = [:]
        for msg in messages {
            switch msg.role {
            case "user" where !msg.isToolContext:
                pending = []
            case "tool" where msg.content.contains("\"source\""):
                if let obj = (try? JSONSerialization.jsonObject(with: Data(msg.content.utf8))) as? [String: Any],
                   let source = obj["source"] as? String, !pending.contains(source) {
                    pending.append(source)
                }
            case "assistant" where msg.toolCalls.isEmpty && !msg.content.isEmpty:
                let all = msg.sources + pending.filter { !msg.sources.contains($0) }
                if !all.isEmpty { out[msg.id] = all }
                pending = []
            default:
                break
            }
        }
        return out
    }
}

extension ChatMessage {
    /// Each answer's citations (adr/0012): the `[doc:page]` markers in its
    /// text that match a page a project tool returned in its turn, one per
    /// page, plus any it was saved with. A marker that matches none stays
    /// plain text.
    static func citationsByAnswer(_ messages: [ChatMessage]) -> [UUID: [Citation]] {
        var returned: [Citation] = []
        var out: [UUID: [Citation]] = [:]
        for msg in messages {
            switch msg.role {
            case "user" where !msg.isToolContext:
                // The pages its turn's requests carried pinned.
                returned = msg.returnedCitations
            case "tool":
                returned += msg.returnedCitations
            case "assistant" where !msg.content.isEmpty:
                // Text beside a tool call too ("the deadline is ten days
                // [1:2]", then a read): it's shown and saved as well. The
                // turn's pages stay citable until its last answer.
                let all = CitationMarkers.unique(msg.citations + CitationMarkers.resolve(msg.content, returned: returned))
                if !all.isEmpty { out[msg.id] = all }
                if msg.toolCalls.isEmpty { returned = [] }
            default:
                break
            }
        }
        return out
    }

    /// What request pruning and compaction look at (LLMTrayCore).
    var historyEntry: HistoryEntry {
        HistoryEntry(role: role, isToolContext: isToolContext,
                     toolCalls: toolCalls.map { HistoryCall(id: $0.id, name: $0.name) }, toolCallID: toolCallID,
                     isRefusal: isRefusal, hasContent: hasMedia || !content.isEmpty)
    }
}

extension Array {
    /// Used for msg.imageDurations[safe: i] in ContentView -- images and
    /// their durations are meant to stay index-aligned, but an old
    /// resumed session predating imageDurations decodes that array as
    /// empty (see PersistedMessage), so a plain subscript would crash.
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

struct ChatSettings {
    var temperature: Double = 0.6
    var topP: Double = 0.95
    /// 0 = top-k off.
    var topK: Int = 0
    var maxTokens: Int = 16384
    var systemPrompt: String = ""
    var enableImageGeneration: Bool = false
    var enableMusicGeneration: Bool = false
    var musicModel: MusicModel = .turbo
    var musicCreativity: Double = 0.42
    var musicAdherence: Double = 0.5
    var musicBitrate: Int = 256
    var creatorMode: Bool = false
    var creatorCountdown: Int = 3
    var enabledTools: Set<String> = Set(Profile.defaultEnabledTools)
    var imageGenModel: ImageGenModel = .gptqMixed
    /// The model edit_image uses; nil = no editing.
    var imageEditModel: ImageGenModel?
    var unloadModelDuringImageGen: Bool = true
    var imageQuality: ImageQuality = .balanced
    /// The model the turn is for, and its max-tokens cap -- so the settings
    /// can be re-resolved mid-turn (a tool switched off stops at once).
    var modelPath: String?
    var maxTokensCap: Int = 32768
    /// The chat model accepts images (view_image is offered only then).
    var modelSupportsVision: Bool = false
    /// The model hears audio: a user message's recordings go as input_audio.
    var modelSupportsAudio: Bool = false
    /// What the model's template offers for thinking, and the effort asked
    /// (the composer's picker): the request's fields (Thinking.requestFields).
    var thinkingStyle: ThinkingStyle = .none
    var thinkingEffort: ThinkingEffort = .high
    /// A looped model's (Dory's) own loop count, nil for other models; and
    /// the composer's pick, 0 = the profile's. Sent as recurrent_loops.
    var modelLoops: Int?
    var recurrentLoops = 0
    /// Appended to the system prompt whenever tools are offered.
    var toolUsePolicy: String = Profile.defaultToolUsePolicy
    /// Rounds of tool calls per message (the profile's).
    var toolRounds = 10
    /// The chat's project, set when the turn starts (ChatClient) and kept
    /// through its tool rounds like modelPath; nil for a chat in none and
    /// for a temporary chat.
    var project: ProjectContext?
    /// The chat's memory block (adr/0024), set when the turn starts like
    /// `project`; nil in a temporary chat, with memory off, or with no note.
    var memoryBlock: String?
    /// The chat as the folder tools know it (adr/0014), set when the turn
    /// starts while the feature is on; nil: no folder tool is declared.
    var folders: FolderChat?
    /// The saved chat documents go into (its folder), while making
    /// documents is on; nil in a temporary chat or with it off (adr/0020).
    var documentsSession: UUID?
    /// Per tool group: declared always, or on demand (adr/0020).
    var toolLoading: [String: ToolLoading] = ToolGroups.builtIn
    /// The on-demand groups this chat has loaded (load_tools, the + menu).
    var loadedToolGroups: Set<String> = []
    /// MCP servers' tools may be declared (adr/0027): a saved chat; never a
    /// temporary one.
    var mcpChat = false
    /// A temporary chat with its tools turned off (TemporaryChatTools):
    /// none is declared, and a call is refused.
    var toolsOff = false
    /// The profile's name, for an answer's details.
    var profileName: String?
    /// Voice conversation (adr/0031): the voice-mode prompt joins the
    /// profile's. Set by ChatClient from its own flag on every request.
    var voiceMode = false
    /// A spoken answer can't keep the user waiting in silence while the
    /// model thinks (adr/0031): a voice conversation doesn't think.
    var effectiveThinkingEffort: ThinkingEffort { voiceMode ? .off : thinkingEffort }
    /// The request's recurrent_loops: nil keeps the server's (the profile's).
    var effectiveRecurrentLoops: Int? {
        RecurrentLoops.requestValue(modelLoops: modelLoops, picked: recurrentLoops)
    }

    /// The chat settings a model's profile resolves to.
    init(profile p: ResolvedProfile, maxTokensCap: Int) {
        profileName = p.profileName
        temperature = p.temperature
        topP = p.topP
        topK = p.topK
        maxTokens = min(p.maxTokens, maxTokensCap)
        self.maxTokensCap = maxTokensCap
        systemPrompt = p.systemPrompt
        enableImageGeneration = p.enableImageGeneration
        enableMusicGeneration = p.enableMusicGeneration
        musicModel = MusicModel(rawValue: p.musicModel) ?? .turbo
        musicCreativity = p.musicCreativity
        musicAdherence = p.musicAdherence
        musicBitrate = p.musicBitrate
        creatorMode = p.creatorMode
        creatorCountdown = p.creatorCountdown
        enabledTools = Set(p.enabledTools)
        imageGenModel = ImageGenModel(rawValue: p.imageGenModel) ?? .gptqMixed
        imageEditModel = ImageGenModel(rawValue: p.imageEditModel).flatMap { $0.supportsEditing ? $0 : nil }
        unloadModelDuringImageGen = p.unloadModelDuringImageGen
        imageQuality = ImageQuality(rawValue: p.imageQuality) ?? .balanced
        toolUsePolicy = p.toolUsePolicy
        toolRounds = p.toolRounds
        toolLoading = p.toolLoading
    }

    init() {}
}

extension ChatSettings {
    /// What a request for `modelID` is sent with: its profile (layered on
    /// Default), max tokens capped at the model's trained context. Shared by
    /// the chat view and compaction, which also runs with no view on screen.
    @MainActor
    static func forModel(_ modelID: String?, supportsVision: Bool, maxContext: Int? = nil,
                         thinkingStyle: ThinkingStyle = .none, supportsAudio: Bool = false) -> ChatSettings {
        let cap = maxContext ?? Self.maxContext(forModel: modelID)
        var settings = ChatSettings(profile: ProfileManager.shared.resolved(for: modelID), maxTokensCap: cap)
        // Apple's context holds the input and the answer: at most half for
        // the answer, so the input budget (pinned files, history) has room.
        if modelID == AppleSystemModel.id { settings.maxTokens = min(settings.maxTokens, max(256, cap / 2)) }
        settings.modelSupportsVision = supportsVision
        settings.thinkingStyle = thinkingStyle
        settings.modelSupportsAudio = supportsAudio
        settings.thinkingEffort = ThinkingEffort(rawValue: UserDefaults.standard[Pref.thinkingEffort]) ?? .high
        settings.modelLoops = modelID.flatMap { ModelDiscovery.pickableLoops(modelPath: $0) }
        settings.recurrentLoops = UserDefaults.standard[Pref.recurrentLoops]
        settings.modelPath = modelID
        return settings
    }

    /// The model's trained context ceiling (max_position_embeddings);
    /// 32768 only when its config.json doesn't say.
    static func maxContext(forModel modelID: String?) -> Int {
        // Apple's model: its context holds the input and the answer both.
        if modelID == AppleSystemModel.id { return AppleSystemModel.contextSize ?? 4096 }
        return max(64, modelID.flatMap(ModelDiscovery.maxContextLength(forModelPath:)) ?? 32768)
    }
}
