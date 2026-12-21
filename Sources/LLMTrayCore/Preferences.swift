import Foundation

/// A UserDefaults key with its type and default, declared once (see `Pref`)
/// instead of a string literal and a default repeated at every use.
public struct PrefKey<Value> {
    public let name: String
    public let defaultValue: Value

    public init(_ name: String, default defaultValue: Value) {
        self.name = name
        self.defaultValue = defaultValue
    }
}

/// Every app-level (not per-profile) setting. Per-model settings live in
/// profiles (ProfileManager), aliases in ModelAliasStore.
public enum Pref {
    // Server
    public static let port = PrefKey("llmtray.port", default: 8765)
    public static let allowLAN = PrefKey("llmtray.allowLAN", default: false)
    /// Clients must send the API key (APIKeyCheck): off until turned on.
    public static let apiKeyRequired = PrefKey("llmtray.apiKey.required", default: false)
    /// ...but only those connecting from another device: this Mac's apps
    /// go without it.
    public static let apiKeyNetworkOnly = PrefKey("llmtray.apiKey.networkOnly", default: true)
    /// Usage statistics (UsageLedger) are kept: off until turned on.
    public static let usageStatsEnabled = PrefKey("llmtray.usageStats.enabled", default: false)
    /// Experimental: a MoE model that doesn't fit runs with its routed
    /// experts read from disk as needed (runtime --experts-on-disk).
    public static let expertsOnDisk = PrefKey("llmtray.expertsOnDisk.enabled", default: false)
    /// `ModelSwitchPolicy` raw value: an outside client asking for another model.
    public static let modelSwitchPolicy = PrefKey("llmtray.modelSwitchPolicy", default: ModelSwitchPolicy.auto.rawValue)
    /// Chat templates (TemplateAudit fingerprints) the user chose to load
    /// despite findings.
    public static let approvedTemplates = PrefKey<[String]>("llmtray.templateAudit.approved", default: [])
    public static let verboseServerLogging = PrefKey("llmtray.verboseServerLogging", default: false)
    public static let stallThresholdSeconds = PrefKey("llmtray.stallThresholdSeconds", default: 60)
    public static let autoRestartStallThreshold = PrefKey("llmtray.autoRestartStallThreshold", default: 3)
    /// 0 = never.
    public static let autoStopIdleMinutes = PrefKey("llmtray.autoStopIdleMinutes", default: 0)
    public static let autoStartOnLaunch = PrefKey("llmtray.autoStartOnLaunch", default: true)
    /// The model the popover (and auto-start) uses -- its path.
    public static let selectedModelID = PrefKey<String?>("selectedModelID", default: nil)
    /// A settings pane to open on the next launch (a relaunch to change the
    /// language, from that pane): read once, then removed.
    public static let settingsPaneAfterRelaunch = PrefKey<String?>("llmtray.settingsPaneAfterRelaunch", default: nil)

    // Chat
    public static let showReasoning = PrefKey("llmtray.showReasoning", default: true)
    /// The composer's thinking effort (ThinkingEffort's raw value), for every
    /// model that thinks: High, as long as it takes, until changed.
    public static let thinkingEffort = PrefKey("llmtray.thinkingEffort", default: ThinkingEffort.high.rawValue)
    /// The composer's loop count for a looped model (NVIDIA Dory), every
    /// chat: 0 = the profile's (Settings > Profiles > Loops), else 1-4.
    public static let recurrentLoops = PrefKey("llmtray.recurrentLoops", default: 0)
    /// Debug: show each tool call (name, arguments) under the answer, with
    /// its result when expanded.
    public static let showToolCalls = PrefKey("llmtray.showToolCalls", default: false)
    public static let compactKeepStart = PrefKey("llmtray.compactKeepStart", default: 4)
    public static let compactKeepEnd = PrefKey("llmtray.compactKeepEnd", default: 6)
    /// 0 = off.
    public static let autoCompactThreshold = PrefKey("llmtray.autoCompactThreshold", default: 0)
    /// The one-time tip in the popover that the chat has a window of its
    /// own was shown (or the window was opened: nothing to tell).
    public static let chatWindowTipShown = PrefKey("llmtray.chatWindowTipShown", default: false)
    /// The chat window shows the chats sidebar.
    public static let chatWindowSidebar = PrefKey("llmtray.chatWindowSidebar", default: true)
    /// The chat window shows the model, profile, tools and temperature
    /// controls too (they're always in the menu bar's popover).
    public static let chatWindowShowsModelControls = PrefKey("llmtray.chatWindowShowsModelControls", default: false)
    /// The saved chats open in tabs (UUID strings), reopened at launch.
    public static let openChatTabs = PrefKey<[String]>("llmtray.openChatTabs", default: [])
    /// A new chat's first answer gets the model to name the chat.
    public static let autoTitleChats = PrefKey("llmtray.autoTitleChats", default: true)
    /// A new temporary chat starts with no tools at all (its wrench menu
    /// turns them back on for that chat).
    /// The runtime update the user put off ("Later" in the popover): its
    /// commit, not offered again until a newer one.
    public static let runtimeUpdateDismissed = PrefKey("llmtray.runtimeUpdate.dismissed", default: "")
    public static let temporaryChatsWithoutTools = PrefKey("llmtray.temporaryChatsWithoutTools", default: false)
    /// A temporary chat's system prompt in place of its profile's; empty:
    /// the profile's.
    public static let temporaryChatInstructions = PrefKey("llmtray.temporaryChatInstructions", default: "")

    /// The download queue (DownloadQueueState as JSON): what the first-run
    /// wizard chose that is still to download or failed, kept across a
    /// relaunch.
    public static let downloadQueue = PrefKey<String?>("llmtray.downloadQueue", default: nil)
    /// Where model downloads come from (ModelDownloadSource's raw value):
    /// Hugging Face with our Kaggle mirror when it can't be reached, or
    /// Kaggle first (adr/0032).
    public static let modelDownloadSource = PrefKey("llmtray.modelDownloadSource", default: ModelDownloadSource.automatic.rawValue)

    // First-run wizard (adr/0013)
    /// The SetupWizard.version finished, skipped or closed; unset on a
    /// fresh install (or an existing one that never saw the wizard).
    public static let onboardingCompleted = PrefKey<Int?>("llmtray.onboarding.completedVersion", default: nil)
    /// The wizard's SetupProgress as JSON while it's open, so a relaunch
    /// resumes it; removed when it's done.
    public static let onboardingProgress = PrefKey<String?>("llmtray.onboarding.progress", default: nil)
    /// The repo of the chat model the wizard is downloading: the server
    /// starts with it once it's in place (then this is removed).
    public static let onboardingStartServerFor = PrefKey<String?>("llmtray.onboarding.startServerFor", default: nil)

    // What's New
    /// The major.minor ("0.8") the What's New window last opened for, or
    /// that a fresh install started on; unset before this window existed.
    public static let whatsNewLastSeen = PrefKey<String?>("llmtray.whatsNew.lastSeen", default: nil)

    // Project files (adr/0012)
    /// Off until turned on in Settings: nothing is indexed, downloaded or
    /// started before, and the project tools aren't declared.
    public static let projectFilesEnabled = PrefKey("llmtray.projectFiles.enabled", default: false)
    /// The "Getting Started" project made on a fresh install (its id), and
    /// what its card knows: the LLMTray guide still to add (once Project
    /// files are on), a message written there, the card hidden.
    public static let gettingStartedProject = PrefKey<String?>("llmtray.gettingStarted.project", default: nil)
    public static let gettingStartedGuidePending = PrefKey("llmtray.gettingStarted.guidePending", default: false)
    public static let gettingStartedWrote = PrefKey("llmtray.gettingStarted.wrote", default: false)
    public static let gettingStartedHidden = PrefKey("llmtray.gettingStarted.hidden", default: false)
    /// Of the context, and of the memory the weights leave, what pinned
    /// files may take (adr/0012, "Pinned files"), in percent.
    public static let pinnedFilesPercent = PrefKey("llmtray.projectFiles.pinnedPercent", default: 50)
    /// The model server's share-out of the GPU memory its weights leave
    /// (ServerLaunch.MemoryShares).
    public static let memoryMarginMB = PrefKey("llmtray.server.memoryMarginMB", default: ServerLaunch.MemoryShares.default.marginMB)
    public static let promptCacheSharePercent = PrefKey("llmtray.server.promptCacheSharePercent", default: ServerLaunch.MemoryShares.default.promptCachePercent)
    public static let prefillSharePercent = PrefKey("llmtray.server.prefillSharePercent", default: ServerLaunch.MemoryShares.default.prefillPercent)
    /// Each model's (by path) last bytes-a-token samples from the server's
    /// counts, which size its pinned files (PinTokenRatios).
    public static let pinTokenSamples = PrefKey<[String: [Double]]>("llmtray.projectFiles.pinTokenSamples", default: [:])
    /// The same of the requests that carried pinned text (and a failed one
    /// of those as 2 bytes a token): they size pinned files first.
    public static let pinTokenPinnedSamples = PrefKey<[String: [Double]]>("llmtray.projectFiles.pinTokenPinnedSamples", default: [:])
    /// Projects whose indexing the user paused (UUID strings): the pause
    /// survives a relaunch.
    public static let projectIndexPaused = PrefKey<[String]>("llmtray.projectFiles.paused", default: [])
    /// The sidebar's projects the user opened (the rest stay closed), for
    /// the window and the popover alike. A UI preference, not the chat
    /// library's: that file is imported, merged and can be read-only.
    public static let expandedProjects = PrefKey<[String]>("llmtray.sidebar.expandedProjects", default: [])
    /// Projects whose indexing the user stopped: nothing is queued for them
    /// at launch until Index Now (or a new file).
    public static let projectIndexStopped = PrefKey<[String]>("llmtray.projectFiles.stopped", default: [])

    // Voice (adr/0016)
    /// Voice conversation's recognizer (`VoiceRecognizer` raw value, adr/0031).
    public static let voiceRecognizer = PrefKey("llmtray.voiceConversation.recognizer", default: "parakeet")
    /// Voice conversation's fillers ("хм…", "сейчас гляну") on silences.
    public static let voiceFillers = PrefKey("llmtray.voiceConversation.fillers", default: true)
    /// Models that hear get the turn's audio too (adr/0031).
    public static let voiceSendAudio = PrefKey("llmtray.voiceConversation.sendAudio", default: false)
    /// Spoken answers: each new answer is read aloud as it streams (the
    /// chat's turn actions); Speak on an answer works either way.
    public static let spokenAnswersAuto = PrefKey("llmtray.spokenAnswers.auto", default: false)
    /// `SpokenVoiceKind` raw value: "system" (macOS voices) or "chatterbox".
    public static let spokenAnswersVoice = PrefKey("llmtray.spokenAnswers.voice", default: "system")
    /// The voice clip Chatterbox imitates, copied into the support folder;
    /// empty: its built-in voice.
    public static let spokenAnswersClip = PrefKey("llmtray.spokenAnswers.clip", default: "")

    // Folder access (adr/0014)
    /// Off until turned on in Settings: no folder tool is declared before.
    public static let folderToolsEnabled = PrefKey("llmtray.folderTools.enabled", default: false)
    /// Chats may make PDF documents (make_document, adr/0020): off until turned on.
    public static let documentsEnabled = PrefKey("llmtray.documents.enabled", default: false)
    /// The + menu may show the model a window, the screen or a browser tab
    /// (adr/0030): off until turned on.
    public static let screenSharingEnabled = PrefKey("llmtray.screenSharing.enabled", default: false)

    // Memory between chats (adr/0024): off until turned on.
    public static let memoryEnabled = PrefKey("llmtray.memory.enabled", default: false)
    /// The kinds learned and sent: MemoryKind raw values, comma-separated.
    public static let memoryKinds = PrefKey("llmtray.memory.kinds", default: "fact,preference,correction,observation")
    /// The memory block's room in a chat request, in tokens.
    public static let memoryBudgetTokens = PrefKey("llmtray.memory.budgetTokens", default: 300)
    public static let memoryMaxActive = PrefKey("llmtray.memory.maxActive", default: 300)
    /// Half-lives in days, per kind.
    public static let memoryHalfLifeFact = PrefKey("llmtray.memory.halfLife.fact", default: 90)
    public static let memoryHalfLifePreference = PrefKey("llmtray.memory.halfLife.preference", default: 180)
    public static let memoryHalfLifeCorrection = PrefKey("llmtray.memory.halfLife.correction", default: 180)
    public static let memoryHalfLifeObservation = PrefKey("llmtray.memory.halfLife.observation", default: 30)
    public static let memoryDeleteExpiredAfterDays = PrefKey("llmtray.memory.deleteExpiredAfterDays", default: 30)
    public static let memoryProjects = PrefKey("llmtray.memory.projects", default: true)
    /// The model memory reads chats with: a model's path, or "" (each
    /// chat's own: the model that answered in it).
    public static let memoryModel = PrefKey("llmtray.memory.model", default: "")
    /// What sorts a chat's messages before they're read (adr/0025): "" the
    /// reading model, or Apple's on-device model ("apple-system"), which
    /// sorts on the Neural Engine before the reading model is needed.
    public static let memorySorter = PrefKey("llmtray.memory.sorter", default: "")
    /// Minutes LLMTray is idle before memory may load its model itself; 0: never.
    public static let memorySwitchIdleMinutes = PrefKey("llmtray.memory.switchIdleMinutes", default: 0)
    /// What's learned is seen in every chat (off: each project keeps its own).
    public static let memoryShareLearned = PrefKey("llmtray.memory.shareLearned", default: false)
    /// A learned fact or observation reaches chats once this many chats
    /// showed it (or the user approved it); preferences and corrections at once.
    public static let memoryFactChats = PrefKey("llmtray.memory.factChats", default: 2)
    /// Hours the user's mood, read from their last messages, reaches new
    /// chats; 0: not read at all.
    public static let memoryMoodHours = PrefKey("llmtray.memory.moodHours", default: 3)
    /// Models memory found can't read chats (their replies unreadable again
    /// and again), one path a line: their chats are read by another model.
    public static let memoryUnfitReaders = PrefKey("llmtray.memory.unfitReaders", default: "")
    /// The notes' language: a language code, or "auto" (the app's).
    public static let memoryLanguage = PrefKey("llmtray.memory.language", default: "auto")
    /// A chat is read for memory after this many quiet minutes.
    public static let memoryIdleMinutes = PrefKey("llmtray.memory.idleMinutes", default: 10)
    /// Read a chat a few seconds after each answer instead of after the
    /// quiet minutes (any request still stops a reading at once).
    public static let memoryReadRightAway = PrefKey("llmtray.memory.readRightAway", default: false)
    /// Deleting a chat forgets notes learned only from it.
    public static let memoryForgetDeletedChats = PrefKey("llmtray.memory.forgetDeletedChats", default: true)

    // Updates
    public static let betaUpdates = PrefKey("llmtray.betaUpdates", default: false)
    public static let checkUpdatesAtLaunch = PrefKey("llmtray.checkUpdatesAtLaunch", default: true)
    /// Sparkle's own key.
    public static let automaticUpdateChecks = PrefKey("SUEnableAutomaticChecks", default: true)

    // Reviews (ReviewStore, ReviewPrompter)
    /// The unsent review (a JSON ReviewDraft), kept until the server takes
    /// it: a failed send is retried with the same idempotency key.
    public static let reviewDraft = PrefKey<Data?>("llmtray.review.draft", default: nil)
    /// When a review was last accepted (seconds since 1970); 0 = never.
    public static let reviewSubmittedAt = PrefKey("llmtray.review.submittedAt", default: 0.0)
    /// The first launch with reviews in the app; 0 = not yet recorded.
    public static let reviewFirstLaunch = PrefKey("llmtray.review.firstLaunch", default: 0.0)
    /// Chat answers that completed without an error.
    public static let reviewAnswerCount = PrefKey("llmtray.review.answerCount", default: 0)
    /// "Later": no prompt before this (seconds since 1970); 0 = not snoozed.
    public static let reviewPromptSnoozedUntil = PrefKey("llmtray.review.snoozedUntil", default: 0.0)
    /// "Don't ask again".
    public static let reviewPromptNever = PrefKey("llmtray.review.neverAsk", default: false)

    // Telemetry (adr/0015)
    /// "Share anonymous usage statistics": on for a new install (the user's
    /// call, 2026-09-29), off for an install from before that which never
    /// chose (TelemetryDefault.settle writes one or the other at launch).
    public static let telemetryEnabled = PrefKey("llmtray.telemetry.enabled", default: true)
    /// The random install ID reports go with (a UUID string); made when
    /// telemetry is turned on, removed when it's turned off.
    public static let telemetryInstallID = PrefKey<String?>("llmtray.telemetry.installID", default: nil)
    /// The last report the server stored, pretty-printed, and its day: shown
    /// in Settings. Removed with the rest when telemetry is turned off.
    public static let telemetryLastSentJSON = PrefKey<String?>("llmtray.telemetry.lastSentJSON", default: nil)
    public static let telemetryLastSentDay = PrefKey<String?>("llmtray.telemetry.lastSentDay", default: nil)
}

extension UserDefaults {
    /// The stored value, or the key's default when nothing (or a value of
    /// another type) is stored.
    public subscript<Value>(key: PrefKey<Value>) -> Value {
        get {
            // bool(forKey:) semantics for Bool, as before: a "YES" / "1"
            // written with `defaults write` (no -bool) still reads as true.
            if Value.self == Bool.self, object(forKey: key.name) != nil {
                return bool(forKey: key.name) as! Value
            }
            return object(forKey: key.name) as? Value ?? key.defaultValue
        }
        set {
            if let optional = newValue as? OptionalProtocol, optional.isNil {
                removeObject(forKey: key.name)
            } else {
                set(newValue, forKey: key.name)
            }
        }
    }
}

private protocol OptionalProtocol {
    var isNil: Bool { get }
}

extension Optional: OptionalProtocol {
    var isNil: Bool { self == nil }
}
