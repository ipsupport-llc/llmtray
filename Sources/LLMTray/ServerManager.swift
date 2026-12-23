import Foundation
import LLMTrayCore
import Combine

enum ServerState: Equatable {
    case stopped
    case starting
    case running(port: Int, model: String)
    case failed(String)
}

@MainActor
final class ServerManager: ObservableObject {
    @Published private(set) var state: ServerState = .stopped {
        didSet { if state != oldValue { refreshPendingLaunchChange() } }
    }
    /// The running model's current profile (or the global verbose-logging
    /// setting) would launch it with different arguments than it's running
    /// with: shown as a "Restart Server" prompt, never applied on its own
    /// (a restart kills in-flight requests). Recomputed on state, profile
    /// and defaults changes -- not per render: it reads model files.
    @Published private(set) var pendingLaunchChange = false
    /// ...and all that changed is the MTP drafter, downloaded since the
    /// start (fetched in the background: the start didn't wait for it).
    @Published private(set) var pendingChangeIsDrafter = false
    private var pendingLaunchObservers: [AnyCancellable] = []
    @Published private(set) var log: String = ""
    /// The running server's command-line arguments (bug reports).
    private(set) var launchedArguments: [String] = []
    // True while at least one request is in flight -- driven directly by
    // ModelProxyServer's beginRequest()/endRequest() around every request it
    // forwards (and around a model switch, which can itself take tens of
    // seconds while the old process stops and the new one loads). Precise
    // by construction: the proxy already knows the exact start/end of every
    // request it handles, for every caller (this app's own chat UI and any
    // external OpenAI-API client alike, since both only ever reach
    // mlx_lm.server through the proxy's public port) -- no need to guess
    // from server log output, which used to require --log-level DEBUG
    // (dropped below) and a debounce timer to bridge gaps between lines,
    // and which never saw a model-switch as "busy" at all.
    @Published private(set) var isBusy: Bool = false
    /// The model process was stopped by idle-unload but the proxy is still
    /// listening, so the next request (in-app or external) reloads it.
    /// The in-app chat stays usable in this state.
    @Published private(set) var isIdleUnloaded: Bool = false

    /// Launching or loading a model (a chat waits for it).
    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    /// A model answers now or reloads on the next request (idle-unloaded).
    var canAnswer: Bool {
        if case .running = state { return true }
        return isIdleUnloaded
    }
    /// Requests in flight through the proxy: more than one means some
    /// wait for the model (a chat shows it).
    @Published private(set) var activeRequestCount = 0

    /// The current model process. Callbacks of an older one (still on its
    /// way out) are recognized by identity and don't touch state.
    private var process: ServerProcess?
    private lazy var proxy = ModelProxyServer(server: self)
    private lazy var installer: MLXRuntimeInstaller = {
        let installer = MLXRuntimeInstaller(log: { [weak self] in self?.appendLog($0) })
        installer.status = { [weak self] in self?.runtimeSetupText = $0 }
        return installer
    }()
    /// The runtime setting up or updating before a start (the status line
    /// says so instead of a bare "Starting…").
    @Published private(set) var runtimeSetupText: String?

    // Last time a request actually started -- checked by the idle-stop
    // timer below (Advanced setting, 0 disables it). Only needs updating
    // in beginRequest(): checkIdleStop already skips while
    // activeRequestCount > 0, so a long-running request can never be
    // judged idle regardless of how stale this timestamp gets meanwhile.
    private(set) var lastActivityAt = Date()
    private var idleStopTimer: Timer?

    // Remembered from the initial start() call so switchModel() (driven by
    // the proxy, not the UI) knows what port/KV settings to keep reusing
    // when a client's `model` field asks for something else.
    private var currentPublicPort: Int?
    private var currentModelPath: String?
    /// The running process's ServerLaunch.restartKey, to tell whether
    /// profile edits since then need a restart (see pendingLaunchChange).
    private var lastRestartKey: [String]?
    /// Its model's context length, read from its files once per launch.
    private var launchedMaxContext: Int?
    private var launchedExtraArgs = ""
    private var currentAlias: String = ""
    /// The --model-alias the running process was started with.
    private var launchedAlias = ""
    private var launchedModelPath: String?
    /// The process we're stopping on purpose (switch, restart, unload):
    /// its exit is expected; any other exit of a running one is a crash.
    private weak var terminating: ServerProcess?
    /// Unloaded for image generation (ChatClient): requests wait for
    /// ensureModelLoaded() instead of reloading the model next to mflux.
    @Published private(set) var suspendedForImageGeneration = false

    /// A model whose chat template TemplateAudit flagged, not loaded: the
    /// app asks whether to load it anyway (approveTemplate) or not
    /// (dismissUnsafeTemplate). One question at a time: the latest model
    /// flagged. Stop withdraws it.
    struct UnsafeTemplate: Identifiable, Equatable {
        let id = UUID()
        let modelPath: String
        var alias: String
        let review: TemplateAudit.Review
    }
    @Published private(set) var unsafeTemplate: UnsafeTemplate?
    static let unsafeTemplateCode = 11
    static let diskFullCode = 12
    /// Don't Load: a client's request doesn't ask again until the app
    /// restarts; the user's own Start does.
    private var declinedTemplates: Set<String> = []

    /// Load Anyway: these exact templates are approved from now on, and the
    /// model loads -- unless the question was withdrawn meanwhile (Stop).
    func approveTemplate(_ flagged: UnsafeTemplate) {
        // A withdrawn question (Stop) approves nothing.
        guard let current = unsafeTemplate, current.id == flagged.id else { return }
        var approved = UserDefaults.standard[Pref.approvedTemplates]
        if !approved.contains(current.review.fingerprint) { approved.append(current.review.fingerprint) }
        UserDefaults.standard[Pref.approvedTemplates] = approved
        declinedTemplates.remove(current.review.fingerprint)
        unsafeTemplate = nil
        if hasModelToReplace {
            // Another model is up, idle-unloaded or out for a picture: switch
            // to this one the way the picker does (it waits for the picture).
            Task { try? await self.switchLoadedModel(to: current.modelPath, alias: current.alias) }
        } else {
            start(modelPath: current.modelPath, port: currentPublicPort ?? UserDefaults.standard[Pref.port], alias: current.alias)
        }
    }

    /// A model is loaded, or unloaded only for now (idle, a picture): a
    /// refused template leaves it as it is.
    private var hasModelToReplace: Bool {
        if case .running = state { return true }
        return isIdleUnloaded || suspendedForImageGeneration
    }

    func dismissUnsafeTemplate(_ flagged: UnsafeTemplate) {
        declinedTemplates.insert(flagged.review.fingerprint)
        if unsafeTemplate?.id == flagged.id { unsafeTemplate = nil }
    }

    /// Throws when the model's chat template has findings the user hasn't
    /// approved, and asks the app (unsafeTemplate). File reads only: called
    /// before anything is unloaded, so a refused switch leaves the loaded
    /// model answering. `byUser`: the user's own Start, asked even after
    /// Don't Load. `failState`: nothing else is loaded -- the state says why.
    private func checkTemplate(modelPath: String, alias: String, byUser: Bool, failState: Bool) throws {
        guard modelPath != AppleSystemModel.id,
              let review = TemplateAudit.review(modelFolder: modelPath),
              !UserDefaults.standard[Pref.approvedTemplates].contains(review.fingerprint) else { return }
        if byUser { declinedTemplates.remove(review.fingerprint) }
        let name = TemplateAudit.uploader(ofModelFolder: modelPath)
        let declined = declinedTemplates.contains(review.fingerprint)
        if !declined {
            if unsafeTemplate?.modelPath == modelPath, unsafeTemplate?.review == review {
                unsafeTemplate?.alias = alias
            } else {
                unsafeTemplate = UnsafeTemplate(modelPath: modelPath, alias: alias, review: review)
            }
        }
        let message = declined
            ? "not loaded: you chose not to load \(name) (its chat template contains commands or hidden code) -- start it in LLMTray to be asked again"
            : "not loaded: \(name)'s chat template contains commands or hidden code -- open LLMTray to review it"
        if failState {
            isIdleUnloaded = false
            state = .failed(message)
        }
        throw NSError(domain: "ServerManager", code: Self.unsafeTemplateCode, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// The free disk (GB) when the last model start was refused for it
    /// (DiskRoom); nil once a check passes. The chat header says so while
    /// another model keeps answering.
    @Published private(set) var diskRefusedFreeGB: Double?
    private var diskRefusalLoggedAt: Date?

    /// A nearly full disk: no model starts (DiskRoom). `failState`: no
    /// other model is answering, so the state says why. An idle-unloaded
    /// model stays so: the next request checks again, after space is freed.
    private func checkDiskRoom(modelPath: String, failState: Bool) throws {
        guard modelPath != AppleSystemModel.id else { return }
        let free = DiskRoom.freeBytes()
        guard let message = DiskRoom.refusal(freeBytes: free) else {
            diskRefusedFreeGB = nil
            return
        }
        diskRefusedFreeGB = Double(max(0, free ?? 0)) / 1_073_741_824
        // Background loads (memory) retry every few seconds: once a minute.
        if diskRefusalLoggedAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            appendLog("--- \(message) ---\n")
            diskRefusalLoggedAt = Date()
        }
        if failState { state = .failed(message) }
        throw NSError(domain: "ServerManager", code: Self.diskFullCode, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // Consecutive endRequestStalled() calls with no successful endRequest()
    // in between -- reset to 0 by any request that actually completes.
    // Used by restartWedgedProcess() below: a single stall can be a
    // legitimately slow request timing out for an unrelated reason, but an
    // unbroken streak means the process itself is the problem.
    private var consecutiveStallCount = 0

    /// Spots mlx_lm.server's generation thread dying in the current
    /// process's output (see generationThreadDied); reset per launch.
    private var logWatch = ServerLogWatch()

    /// When the current process last logged prefill progress: the proxy's
    /// stall watchdog counts it as activity for its in-flight requests
    /// (StallRule), so a slow prefill that sends nothing isn't reset.
    private(set) var lastPrefillProgressAt: Date?

    /// When the current process last sent response bytes to any request.
    private(set) var lastResponseBytesAt: Date?

    /// The last sign of the server at work for anyone: bytes to a request
    /// or prefill progress. A request still waiting for its response
    /// doesn't time out while there is some (StallRule.isStalledWaiting).
    var lastServerActivityAt: Date? {
        [lastPrefillProgressAt, lastResponseBytesAt].compactMap { $0 }.max()
    }

    func noteResponseBytes() { lastResponseBytesAt = Date() }

    /// Launch values auto-tune is trying (BenchmarkRunner): applied on top
    /// of the profile at launch, in memory only -- a quit or crash
    /// mid-sweep leaves the profile as it was, never on a trial value.
    struct LaunchTrial: Equatable {
        /// The model being tuned: another one a client switches to
        /// mid-sweep launches with its own settings.
        var modelPath: String?
        var decodeConcurrency: Int?
        var prefillStepSize: Int?
    }
    var launchTrial = LaunchTrial()

    private func withLaunchTrial(_ profile: ResolvedProfile, modelPath: String) -> ResolvedProfile {
        guard launchTrial.modelPath == modelPath else { return profile }
        var p = profile
        if let v = launchTrial.decodeConcurrency { p.decodeConcurrency = v }
        if let v = launchTrial.prefillStepSize { p.prefillStepSize = v }
        return p
    }
    /// The unfinished last line of the output, for the ready signal.
    private var readyLine = ""
    /// Restarts after a dead generation thread: a model that runs out of
    /// memory again right away ends up failed, not in a restart loop.
    private var threadDeathRestarts = RestartBudget()
    /// The running process logged that its model loaded. A generation
    /// thread that dies before that failed to load the model, and a fresh
    /// process would fail the same way.
    private var modelLoaded = false

    /// mlx_lm.server actually binds here, not to the port the user
    /// configured -- that public port is instead served by `proxy`, which
    /// is what makes switching models based on a request's `model` field
    /// possible at all (mlx_lm.server itself is a single-model process
    /// with no hot-swap; the public-facing port has to be something this
    /// app controls, not the model process itself).
    private var internalPort: Int { (currentPublicPort ?? 8765) + 10_000 }

    // Resumed by checkForReadySignal (ready) or processDidExit (died while
    // starting) -- awaited by launchAndWaitReady, which only ever runs
    // inside a serialized transition, so there is at most one.
    private var startContinuation: CheckedContinuation<Void, Error>?
    /// Bumped by stop(): a transition queued before an explicit Stop must
    /// not bring the server back up after it.
    private var stopEpoch = 0
    /// Raised by every process launch (a switch, a restart, a reload after
    /// an unload): background work binds to the process it was let in on
    /// (adr/0024).
    private(set) var processGeneration = 0
    /// Tail of the transition queue (start / switch / reload / restart):
    /// transitions run strictly one after another, never interleaved.
    private var transitionTail: Task<Void, Never>?
    /// Requests currently being served by the model process. A model switch
    /// or restart waits for these to finish instead of cutting them off.
    private var forwardingCount = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// The public listener is being started (between the model's "ready"
    /// line and the listener actually listening).
    private var proxyStartPending = false

    /// The model the server is (or was last) running -- the auto-tune
    /// sweep writes its results into this model's profile.
    var loadedModelPath: String? { currentModelPath }

    /// Launch settings (KV quantization, prefill, drafter...) come from the
    /// model's profile at every launch, see launchServerProcess -- so a
    /// proxy-driven model switch picks up the new model's own settings too.
    /// Also the way out of `.failed` (Play after an error).
    func start(modelPath: String, port: Int, alias: String) {
        switch state {
        case .stopped, .failed: break
        default: return
        }
        // Unloaded for an image or a song: not next to the generator; it
        // reloads when that's done (ensureModelLoaded).
        guard !suspendedForImageGeneration else { return }
        // The model server listens on port + 10000 (internalPort).
        guard (1...55_535).contains(port) else {
            state = .failed("port \(port) is out of range: use 1-55535")
            return
        }
        state = .starting
        isIdleUnloaded = false
        log = ""

        // A downloaded .app has no venv at all (only run_server.sh's dev
        // flow created one before) -- someone who just dragged LLMTray.dmg
        // to Applications has no terminal-accessible path to run that
        // script anyway, so bootstrapping it here is the only way "download
        // and click Start Server" actually works end to end.
        let epoch = stopEpoch
        Task {
            do {
                try await serialized(epoch: epoch) {
                    // A transition queued ahead of this one may already have
                    // brought exactly this model up.
                    if case .running = self.state, self.currentModelPath == modelPath, self.currentPublicPort == port { return }
                    try self.checkTemplate(modelPath: modelPath, alias: alias, byUser: true, failState: !self.hasModelToReplace)
                    // Otherwise whatever it left running is replaced (waiting
                    // for it to exit on its own could wait forever).
                    await self.terminateAndWaitForExit()
                    try self.checkNotStopped(epoch)
                    // A listener left from a failed run may be on another
                    // port, forwarding to another internal port.
                    // Or with the LAN setting it was bound with: turning
                    // "local network" off must close it to the network.
                    if let listening = self.proxy.publicPort,
                       listening != port || self.proxy.listensOnLAN != UserDefaults.standard[Pref.allowLAN] {
                        self.proxy.stop()
                    }
                    self.currentPublicPort = port
                    self.currentModelPath = modelPath
                    self.currentAlias = alias
                    self.threadDeathRestarts = RestartBudget()
                    self.state = .starting
                    // Apple's model needs no runtime (adr/0025).
                    if modelPath != AppleSystemModel.id { try await self.installer.ensureReady() }
                    try self.checkNotStopped(epoch)
                    try await self.launchAndWaitReady(modelPath: modelPath, alias: alias, epoch: epoch)
                }
            } catch {
                // Only report the failure if the user hasn't already hit
                // Stop meanwhile -- clobbering .stopped back to .failed
                // would resurrect a state they already dismissed. Launch
                // failures set their own, more specific .failed.
                if case .starting = self.state {
                    self.state = .failed("runtime setup failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Called by ModelProxyServer for every request before forwarding it:
    /// makes sure `modelPath` (nil = whatever was last loaded) is the one
    /// running -- switching models or reloading an idle-unloaded one as
    /// needed -- and counts the request as in flight on the process until
    /// its endRequest(). mlx_lm.server has no hot-swap, so a switch really
    /// stops the process and starts a fresh one; the public port stays up
    /// throughout since that's `proxy`, not this process. Transitions are
    /// serialized, and a switch first waits for requests still being served
    /// by the old model, so neither a concurrent switch nor someone else's
    /// generation gets cut off.
    /// `loadIfUnloaded: false` (a bodyless probe like GET /health) forwards
    /// only to a model that's already running: a health check must neither
    /// reload a 20 GB model nor keep one from idle-unloading.
    /// `mayReplaceLoaded` false (an outside client under Ask first / Keep,
    /// its model loaded when it arrived): if another model is running by
    /// the time its turn comes, it's refused (`switchDeclinedCode`) rather
    /// than switching back.
    static let switchDeclinedCode = 8

    /// `onlyIf`: checked inside the serialized transition, before anything
    /// is unloaded -- false refuses it (`switchDeclinedCode`).
    func acquireModel(modelPath target: String?, alias: String, loadIfUnloaded: Bool = true, mayReplaceLoaded: Bool = true,
                      onlyIf: (@MainActor () -> Bool)? = nil) async throws {
        // The model unloaded for an image or a song: the request waits for it
        // to come back instead of failing. Outside the serialized transition
        // (the reload itself goes through it), and again if it was unloaded
        // just as this request got in line. Up to 15 minutes; Stop ends it.
        // A client gone meanwhile is caught when forwarding starts: the
        // proxy's downstream watch sees the closed connection at once and
        // cancels the request.
        let epoch = stopEpoch
        let deadline = Date().addingTimeInterval(15 * 60)
        while true {
            while loadIfUnloaded, suspendedForImageGeneration, epoch == stopEpoch, Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            do {
                try await acquireModelNow(modelPath: target, alias: alias, loadIfUnloaded: loadIfUnloaded,
                                          mayReplaceLoaded: mayReplaceLoaded, epoch: epoch, onlyIf: onlyIf)
                return
            } catch let error as NSError where error.domain == "ServerManager" && error.code == 7
                && loadIfUnloaded && epoch == stopEpoch && Date() < deadline {
                continue
            }
        }
    }

    private func acquireModelNow(modelPath target: String?, alias: String, loadIfUnloaded: Bool, mayReplaceLoaded: Bool,
                                 epoch: Int, onlyIf: (@MainActor () -> Bool)? = nil) async throws {
        try await serialized(epoch: epoch) {
            if let onlyIf, !onlyIf() {
                throw NSError(domain: "ServerManager", code: Self.switchDeclinedCode,
                              userInfo: [NSLocalizedDescriptionKey: "no longer wanted"])
            }
            if !mayReplaceLoaded, let target, target != self.currentModelPath, case .running = self.state {
                throw NSError(domain: "ServerManager", code: Self.switchDeclinedCode,
                              userInfo: [NSLocalizedDescriptionKey: "another model is loaded"])
            }
            if !loadIfUnloaded {
                guard case .running = self.state else {
                    throw NSError(domain: "ServerManager", code: 6, userInfo: [NSLocalizedDescriptionKey: "no model is loaded"])
                }
                self.forwardingCount += 1
                return
            }
            try self.checkAutoLoadAllowed()
            if let target, target != self.currentModelPath {
                // A picture or song holds the GPU (Apple's model answering
                // meanwhile): no MLX model loads next to it -- this waits.
                if self.suspendedForImageGeneration, target != AppleSystemModel.id {
                    throw NSError(domain: "ServerManager", code: 7, userInfo: [NSLocalizedDescriptionKey: "a picture or song is being made -- the model loads after it"])
                }
                // Before anything changes: a refused template leaves the
                // loaded model answering.
                try self.checkTemplate(modelPath: target, alias: alias, byUser: false, failState: !self.hasModelToReplace)
                // A nearly full disk: likewise, before the loaded model goes.
                try self.checkDiskRoom(modelPath: target, failState: !self.hasModelToReplace)
                // From Apple's model the runtime may never have been set up
                // (a first run that started with it): before anything changes,
                // so a failed setup leaves Apple's model answering.
                if target != AppleSystemModel.id {
                    try await self.installer.ensureReady()
                    try self.checkNotStopped(epoch)
                }
                await self.waitForForwardsToDrain()
                try self.checkNotStopped(epoch)
                // Again after those waits: a picture or song may
                // have started meanwhile (Apple's model let it go ahead).
                if self.suspendedForImageGeneration, target != AppleSystemModel.id {
                    throw NSError(domain: "ServerManager", code: 7, userInfo: [NSLocalizedDescriptionKey: "a picture or song is being made -- the model loads after it"])
                }
                // The disk again, after those waits: before the loaded model goes.
                try self.checkDiskRoom(modelPath: target, failState: !self.hasModelToReplace)
                await self.terminateAndWaitForExit()
                try self.checkNotStopped(epoch)
                self.currentModelPath = target
                self.currentAlias = alias
                // Another model's restarts say nothing about this one.
                self.threadDeathRestarts = RestartBudget()
                try await self.launchAndWaitReady(modelPath: target, alias: alias, epoch: epoch)
            } else {
                try await self.loadIfNeeded(epoch: epoch)
            }
            self.forwardingCount += 1
        }
    }

    /// The user picked another model (the picker, or the header's Load):
    /// the loaded one switches now, the way a request for it would -- same
    /// serialization, same drain -- instead of on the next message.
    func switchLoadedModel(to modelPath: String, alias: String) async throws {
        beginRequest(activity: true)
        do {
            try await acquireModel(modelPath: modelPath, alias: alias)
        } catch {
            endRequest(forwarded: false)
            throw error
        }
        endRequest(forwarded: true)
    }

    /// Memory's model, loaded by memory (adr/0024, "Load it itself"): only
    /// if, when its turn comes among the transitions, nothing else is at the
    /// model (this switch aside), no picture or voice holds it unloaded, and
    /// `stillWanted` holds. Not use: it doesn't keep the model from
    /// idle-unloading.
    func switchLoadedModelInBackground(to modelPath: String, alias: String, stillWanted: @escaping @MainActor () -> Bool) async throws {
        beginRequest(activity: false)
        do {
            try await acquireModel(modelPath: modelPath, alias: alias, onlyIf: { [weak self] in
                guard let self else { return false }
                return self.activeRequestCount == 1 && !self.suspendedForImageGeneration && stillWanted()
            })
        } catch {
            endRequest(forwarded: false, activity: false)
            throw error
        }
        endRequest(forwarded: true, activity: false)
    }

    /// The name the running mlx_lm.server knows its own model by -- what
    /// the proxy puts in every forwarded body (see ProxyRequestBody).
    /// "default_model" is always mapped to the launch model, adapter and
    /// drafter; an alias only when one was given at launch.
    var backendModelName: String {
        launchedAlias.isEmpty ? "default_model" : launchedAlias
    }

    /// The model a request name means when the catalog no longer knows it
    /// by that name: the alias the running model was started with (it was
    /// renamed since, and a chat or benchmark still uses the old one).
    func modelPath(launchedAs name: String) -> String? {
        guard !launchedAlias.isEmpty, name == launchedAlias else { return nil }
        return launchedModelPath
    }

    /// Reloads the last-used model if it isn't running (idle-unloaded, or
    /// stopped for image generation, see unloadModel). A no-op when it's
    /// already running.
    func ensureModelLoaded() async throws {
        let epoch = stopEpoch
        suspendedForImageGeneration = false
        try await serialized(epoch: epoch) {
            try await self.loadIfNeeded(epoch: epoch)
        }
    }

    private func loadIfNeeded(epoch: Int) async throws {
        if case .running = state { return }
        try checkAutoLoadAllowed()
        guard let modelPath = currentModelPath else { return }
        if modelPath != AppleSystemModel.id { try await installer.ensureReady() }
        try checkNotStopped(epoch)
        try await launchAndWaitReady(modelPath: modelPath, alias: currentAlias, epoch: epoch)
    }

    /// Restarts the *same* model. Triggered by endRequestStalled() below
    /// after too many consecutive stalls: a mlx_lm.server worker thread can
    /// die (e.g. a METAL out-of-memory error) without taking the whole
    /// process down with it, since Python just prints a traceback and kills
    /// that one thread -- the process looks alive to
    /// Process.terminationHandler, but every request after that hangs
    /// forever, since nothing left is generating anything.
    /// `wedged` is the process found wedged, taken when that was noticed:
    /// the restart is queued behind other transitions, and a switch or
    /// restart ahead of it may already have replaced that process.
    private func restartWedgedProcess(_ wedged: ServerProcess?, because reason: String = "repeated stalls") async {
        let epoch = stopEpoch
        do {
            try await serialized(epoch: epoch) {
                guard case .running = self.state, wedged != nil, self.process === wedged else { return }
                self.appendLog("--- restarting the model process after \(reason) ---\n")
                try await self.restartSameModel(epoch: epoch)
            }
        } catch {
            if case .starting = state {
                state = .failed("auto-restart failed: \(error.localizedDescription)")
            }
        }
    }

    /// Restart-in-place to pick up changed launch settings (Restart banner,
    /// the benchmark's auto-tune sweep): they're only read at process launch
    /// (see launchServerProcess).
    func restartToApplyLaunchSettings() async throws {
        let epoch = stopEpoch
        try await serialized(epoch: epoch) {
            guard case .running = self.state else {
                throw NSError(domain: "ServerManager", code: 5, userInfo: [NSLocalizedDescriptionKey: "server isn't running"])
            }
            try await self.restartSameModel(epoch: epoch)
        }
    }

    /// The model restarted on a runtime update (RuntimeManager's pending
    /// pin): stopped, the runtime installed -- its progress on the status
    /// line -- and started again. Not running: the update installs at the
    /// next start.
    func restartToUpdateRuntime() async throws {
        let epoch = stopEpoch
        try await serialized(epoch: epoch) {
            // Apple's model has no runtime; another that isn't running is
            // updated by the caller instead.
            guard let modelPath = self.currentModelPath, modelPath != AppleSystemModel.id, case .running = self.state else { return }
            await self.waitForForwardsToDrain()
            try self.checkNotStopped(epoch)
            await self.terminateAndWaitForExit()
            try self.checkNotStopped(epoch)
            self.state = .starting
            do {
                try await self.installer.ensureReady()
            } catch {
                if case .starting = self.state { self.state = .failed("runtime update failed: \(error.localizedDescription)") }
                throw error
            }
            try self.checkNotStopped(epoch)
            try await self.launchAndWaitReady(modelPath: modelPath, alias: self.currentAlias, epoch: epoch)
        }
    }

    private func restartSameModel(epoch: Int) async throws {
        guard let modelPath = currentModelPath else { return }
        await waitForForwardsToDrain()
        try checkNotStopped(epoch)
        await terminateAndWaitForExit()
        try checkNotStopped(epoch)
        try await launchAndWaitReady(modelPath: modelPath, alias: currentAlias, epoch: epoch)
    }

    // MARK: - Transition plumbing

    /// Runs `body` after every previously queued transition has finished.
    /// Throws without running it if stop() was called since `epoch`.
    private func serialized(epoch: Int, _ body: @escaping @MainActor () async throws -> Void) async throws {
        let previous = transitionTail
        let task = Task { @MainActor in
            await previous?.value
            try self.checkNotStopped(epoch)
            try await body()
        }
        transitionTail = Task { @MainActor in _ = try? await task.value }
        try await task.value
    }

    /// Requests may bring the model (back) up only while it's running or
    /// idle-unloaded -- never after an explicit Stop (a connection accepted
    /// just before it, or an image generation that unloaded the model and
    /// reloads it afterwards) or a failure the user hasn't acted on.
    private func checkAutoLoadAllowed() throws {
        if case .running = state { return }
        if suspendedForImageGeneration {
            throw NSError(domain: "ServerManager", code: 7, userInfo: [NSLocalizedDescriptionKey: "the model is unloaded while an image is being generated -- try again in a moment"])
        }
        guard isIdleUnloaded else {
            throw NSError(domain: "ServerManager", code: 4, userInfo: [NSLocalizedDescriptionKey: "the server isn't running"])
        }
    }

    private func checkNotStopped(_ epoch: Int) throws {
        guard epoch == stopEpoch else {
            throw NSError(domain: "ServerManager", code: 4, userInfo: [NSLocalizedDescriptionKey: "the server was stopped"])
        }
    }

    /// Launches the model and returns once it answers (or throws if it
    /// dies first / can't be launched). A previous process still on its
    /// way out (Stop, idle-unload) is waited for first -- it holds the
    /// internal port.
    private func launchAndWaitReady(modelPath: String, alias: String, epoch: Int) async throws {
        if let old = process { await old.waitForExit() }
        if modelPath == AppleSystemModel.id {
            try checkNotStopped(epoch)
            try await startAppleListener()
            return
        }
        try checkNotStopped(epoch)
        // Every other way in (reload after idle unload, restarts).
        try checkTemplate(modelPath: modelPath, alias: alias, byUser: false, failState: true)
        try checkDiskRoom(modelPath: modelPath, failState: true)
        await reapOrphans()
        try checkNotStopped(epoch)
        state = .starting
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startContinuation = continuation
            launchServerProcess(modelPath: modelPath, alias: alias)
        }
    }

    private func waitForForwardsToDrain() async {
        guard forwardingCount > 0 else { return }
        appendLog("--- waiting for \(forwardingCount) in-flight request(s) to finish ---\n")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            drainWaiters.append(continuation)
        }
    }

    /// An Apple request arrives (adr/0025): counted like a forward from then
    /// on -- queued ones too -- so a switch waits for every one of them.
    /// Paired with endRequest(forwarded: true).
    func beginServingApple() { forwardingCount += 1 }

    private func forwardEnded() {
        forwardingCount = max(0, forwardingCount - 1)
        guard forwardingCount == 0 else { return }
        let waiters = drainWaiters
        drainWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// `--draft-model` value for the model's MTP drafter (see
    /// ModelDiscovery.mtpDrafterRepo), or nil. Only when the installed
    /// mlx-lm actually has the drafter architecture: an older pinned
    /// runtime would fail to load it and the whole server start with it,
    /// so the setting simply has no effect until Check for Updates brings
    /// in a runtime that supports it. A --draft-model the user put in the
    /// extra arguments wins. Only ever its folder in the hub cache: one not
    /// downloaded yet (~450MB) is fetched in the background while the
    /// model starts without it, and a later start uses it (a restart is
    /// offered once it's there -- pendingLaunchChange).
    private func mtpDrafterArgument(forModelPath modelPath: String, profile: ResolvedProfile) -> String? {
        switch drafterPlan(forModelPath: modelPath, profile: profile) {
        case .none:
            return nil
        case .runtimeTooOld:
            appendLog("--- MTP drafter available for this model, but the installed mlx-lm runtime doesn't support it yet (Check for Updates) ---\n")
            return nil
        case .use(let folder):
            appendLog("--- speculative decoding with MTP drafter \(folder) ---\n")
            return folder
        case .startWithoutAndDownload(let repo):
            appendLog("--- MTP drafter not downloaded yet: starting without it; downloading in the background ---\n")
            fetchDrafterInBackground(repo)
            return nil
        }
    }

    private func drafterPlan(forModelPath modelPath: String, profile: ResolvedProfile) -> ServerLaunch.DrafterPlan {
        let repo = ModelDiscovery.mtpDrafterRepo(forModelPath: modelPath)
        return ServerLaunch.drafterPlan(
            for: profile, knownRepo: repo,
            runtimeSupports: repo.map(MLXRuntimeInstaller.supportsDrafter) ?? false,
            localSnapshot: repo.flatMap { HFHubCache.localSnapshot(repo: $0) }
        )
    }

    /// The drafter this model can actually use: one is known for it, the
    /// installed runtime has the architecture (an older pinned runtime
    /// would fail to load it and the whole server start with it), and it's
    /// downloaded -- its folder, so a start doesn't ask the Hub (and works
    /// offline).
    private func availableDrafter(forModelPath modelPath: String) -> String? {
        guard let repo = ModelDiscovery.mtpDrafterRepo(forModelPath: modelPath),
              MLXRuntimeInstaller.supportsDrafter(repo) else { return nil }
        return HFHubCache.localSnapshot(repo: repo)
    }

    /// Model folders whose MTP head a start is fetching, and repos known to
    /// have none (asked once per run).
    private var headFetches: Set<String> = []
    private var reposWithoutHead: Set<String> = []
    /// Folders whose fetch failed (offline...): tried again at their next
    /// start, not at every settings change meanwhile.
    private var failedHeadFetches: Set<String> = []
    /// Folders whose repo's head is for another architecture.
    private var foldersWithOtherModel: Set<String> = []

    /// A Qwen 3.5 model whose config declares an MTP head but whose folder
    /// hasn't got it (installed before we published heads): the head is
    /// fetched from its repo in the background, the model runs without it,
    /// and a restart is offered once it's there. Only our own repos
    /// (ModelDiscovery.mtpHeadRepo), only when the profile wants drafting
    /// and the runtime can use the head; it's put in place only if the
    /// model is still there and still wants it.
    private func fetchMTPHeadIfMissing(modelPath: String, profile: ResolvedProfile, atStart: Bool = false) {
        if atStart { failedHeadFetches.remove(modelPath) }
        guard Self.wantsMTPHead(profile), !failedHeadFetches.contains(modelPath), !foldersWithOtherModel.contains(modelPath),
              ModelDiscovery.declaresMTPHead(forModelPath: modelPath),
              !ModelDiscovery.hasMTPHead(forModelPath: modelPath),
              MLXRuntimeInstaller.supportsMTPHead,
              let repo = ModelDiscovery.mtpHeadRepo(forModelPath: modelPath),
              !reposWithoutHead.contains(repo),
              headFetches.insert(modelPath).inserted else { return }
        Task { [weak self] in
            let result = await MTPHeadDownload.fetch(repo: repo)
            guard let self else { return }
            self.headFetches.remove(modelPath)
            switch result {
            case .downloaded(let staged):
                defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                // Removed meanwhile, or the switch turned off: not put back.
                guard FileManager.default.fileExists(atPath: modelPath + "/config.json"),
                      Self.wantsMTPHead(ProfileManager.shared.resolved(for: modelPath)) else { return }
                switch MTPHeadDownload.install(staged, into: modelPath) {
                case .installed:
                    break
                case .otherModel:
                    // This folder holds another model: not asked for again
                    // this run (another folder of the repo may still fit).
                    self.appendLog("--- MTP head for \(repo) not installed: its config describes another model ---\n")
                    self.foldersWithOtherModel.insert(modelPath)
                    return
                case .failed(let error):
                    self.appendLog("--- MTP head for \(repo) didn't install (\(error)); trying again at a later start ---\n")
                    self.failedHeadFetches.insert(modelPath)
                    return
                }
                self.appendLog("--- MTP head for \(repo) downloaded: restart the server to use it ---\n")
                self.refreshPendingLaunchChange()
            case .notPublished:
                self.reposWithoutHead.insert(repo)
            case .failed(let error):
                self.appendLog("--- MTP head for \(repo) didn't download (\(error)); trying again at a later start ---\n")
                self.failedHeadFetches.insert(modelPath)
            }
        }
    }

    /// The profile drafts with an MTP head: its switch is on and its own
    /// extra arguments don't pick a drafter.
    private static func wantsMTPHead(_ profile: ResolvedProfile) -> Bool {
        profile.mtpDrafter && !ServerLaunch.extraArgsSetDrafter(profile)
    }

    /// Drafters a server start is fetching (MTPDrafterDownload); one that
    /// failed (offline) is tried again at a later start.
    private var drafterFetches: Set<String> = []

    private func fetchDrafterInBackground(_ repo: String) {
        guard drafterFetches.insert(repo).inserted else { return }
        Task { [weak self] in
            let error = await MTPDrafterDownload.fetch(repo)
            guard let self else { return }
            self.drafterFetches.remove(repo)
            if let error {
                self.appendLog("--- MTP drafter \(repo) didn't download (\(error)); trying again at a later start ---\n")
            } else {
                self.appendLog("--- MTP drafter \(repo) downloaded: restart the server to use it ---\n")
                // Offered, never applied on its own: a restart would cut off
                // a chat in progress.
                self.refreshPendingLaunchChange()
            }
        }
    }

    /// The model-specific facts the launch arguments depend on; drafterRepo
    /// is the drafter *available* to the model (see ServerLaunch.drafter).
    /// `lowMemoryWeights`: the profile's Save memory, which leaves the
    /// lookup tables out of the weights the GPU memory is sized by.
    /// `withoutMTPHead`: as if the folder had no MTP head (weights included),
    /// to tell a restart that only brings in a downloaded head.
    private func launchContext(modelPath: String, alias: String, drafterRepo: String?, lowMemoryWeights: Bool,
                               withoutMTPHead: Bool = false) -> ServerLaunch.Context {
        let head = !withoutMTPHead && ModelDiscovery.hasMTPHead(forModelPath: modelPath)
        // A drafter's weights sit in GPU memory beside the model's.
        let drafter = drafterRepo.map { ModelWeights.bytes(inFolder: $0) } ?? 0
        let memory = Self.memoryFacts(forModelPath: modelPath, lowMemoryWeights: lowMemoryWeights, withMTPHead: head,
                                      drafterBytes: drafter)
        var context = ServerLaunch.Context(
            modelPath: modelPath,
            internalPort: internalPort,
            alias: alias,
            disallowQuantizedKV: ModelDiscovery.disallowsQuantizedKV(forModelPath: modelPath),
            drafterRepo: drafterRepo,
            maxContext: ModelDiscovery.maxContextLength(forModelPath: modelPath),
            verboseLogging: UserDefaults.standard[Pref.verboseServerLogging],
            prefillMemoryMB: memory.prefillMemoryMB,
            bufferCacheMB: memory.bufferCacheMB,
            gpuHeadroomBytes: memory.gpuHeadroomBytes,
            memoryShares: Self.memoryShares,
            supportsLowMemoryWeights: memory.supportsLowMemoryWeights,
            mtpHead: head && memory.supportsMTPHead && ModelDiscovery.declaresMTPHead(forModelPath: modelPath),
            expertsOnDiskShare: memory.expertsOnDiskShare,
            expertsOnDiskAuto: memory.expertsOnDiskAuto,
            layersOnDiskAuto: memory.layersOnDiskAuto,
            modelLoops: MLXRuntimeInstaller.serverSupportsFlag("--recurrent-loops") ? ModelDiscovery.recurrentLoops(modelPath: modelPath) : nil
        )
        context.blockDrafter = drafterRepo.map(Drafters.isBlockDrafter(folder:)) ?? false
        return context
    }

    /// What the launch sizes by the GPU memory the model leaves.
    private struct MemoryFacts {
        var prefillMemoryMB: Int?
        var bufferCacheMB: Int?
        var gpuHeadroomBytes: Int64?
        var supportsLowMemoryWeights = false
        var supportsMTPHead = false
        /// Experts on disk (experimental): the share kept in memory.
        var expertsOnDiskShare: Double?
        /// The runtime decides what stays on disk from the free memory.
        var expertsOnDiskAuto = false
        var layersOnDiskAuto = false
    }

    /// Read once per model folder, installed runtime (a runtime update
    /// changes the key) and GPU wired limit (raising it with sysctl counts
    /// at the next start): the flag check reads server.py, the weights'
    /// size walks the folder.
    private static var memoryFactsCache: [String: MemoryFacts] = [:]

    /// Settings > Server > Memory.
    static var memoryShares: ServerLaunch.MemoryShares {
        let d = UserDefaults.standard
        return ServerLaunch.MemoryShares(marginMB: d[Pref.memoryMarginMB], promptCachePercent: d[Pref.promptCacheSharePercent],
                                         prefillPercent: d[Pref.prefillSharePercent])
    }

    private static func memoryFacts(forModelPath modelPath: String, lowMemoryWeights: Bool, withMTPHead: Bool,
                                    drafterBytes: Int64 = 0) -> MemoryFacts {
        let runtime = (try? FileManager.default.attributesOfItem(atPath: MLXRuntimeInstaller.venvDir + "/lib"))?[.modificationDate] as? Date
        // An in-place reinstall rewrites server.py without touching lib/.
        let server = MLXRuntimeInstaller.sitePackageDirs.compactMap {
            (try? FileManager.default.attributesOfItem(atPath: "\($0)/mlx_lm/server.py"))?[.modificationDate] as? Date
        }.map { String($0.timeIntervalSince1970) }.joined(separator: ",")
        let shares = memoryShares
        let key = modelPath + "|" + String(runtime?.timeIntervalSince1970 ?? 0) + "|" + server + "|" + String(HardwareProbe.wiredLimitMB ?? -1)
            + "|\(shares.marginMB)/\(shares.promptCachePercent)/\(shares.prefillPercent)|\(lowMemoryWeights)"
            // A downloaded MTP head adds to the weights.
            + "|\(withMTPHead)|\(UserDefaults.standard[Pref.expertsOnDisk])|\(drafterBytes)"
        if let known = memoryFactsCache[key] { return known }
        let limit = HardwareProbe.current().gpuLimitBytes
        let supportsLowMemory = MLXRuntimeInstaller.serverSupportsFlag("--mmap-lookup-tables")
            && MLXRuntimeInstaller.serverSupportsFlag("--lazy-towers")
        // Tables read from disk take no GPU memory: the prompt cache and the
        // prefill get that room (an 8 GB Mac had none left for a cache).
        var weights = ModelWeights.bytes(inFolder: modelPath)
        if !withMTPHead, let head = (try? FileManager.default.attributesOfItem(
            atPath: modelPath + "/" + ModelDiscovery.mtpHeadFile))?[.size] as? Int64 {
            weights = max(0, weights - head)
        }
        weights += drafterBytes
        if lowMemoryWeights, supportsLowMemory {
            let tables = MLXRuntimeInstaller.declaredLookupTables(modelTypes: ModelWeights.modelTypes(inFolder: modelPath))
            weights = max(0, weights - ModelWeights.lookupTableBytes(inFolder: modelPath, tables: tables))
        }
        // Experimental: a MoE model that doesn't fit keeps only a share of
        // its routed experts in memory; the rest is sized by what stays.
        var expertsShare: Double?
        var expertsAuto = false, layersAuto = false
        if UserDefaults.standard[Pref.expertsOnDisk], MLXRuntimeInstaller.serverSupportsFlag("--experts-on-disk") {
            let experts = ModelWeights.routedExpertBytes(inFolder: modelPath)
            if let share = ServerLaunch.expertsOnDiskShare(gpuLimitBytes: limit, weightsBytes: weights, expertBytes: experts, shares: shares) {
                expertsShare = share
                weights -= Int64(Double(experts) * (1 - share))
            }
            // A runtime that checks the free memory itself: a MoE model's
            // experts whenever it's short; another model's layers only when
            // it's bigger than the GPU memory. The GPU memory left is sized
            // by what can stay.
            if MLXRuntimeInstaller.serverSupportsFlag("--layers-on-disk") {
                expertsAuto = experts > 0
                let resident = ServerLaunch.residentWeightsBytes(gpuLimitBytes: limit, weightsBytes: weights, shares: shares)
                layersAuto = experts == 0 && resident < weights
                // A MoE model's weights are already cut by its share when
                // it doesn't fit; one that fits keeps them all.
                if layersAuto { weights = resident }
            }
        }
        let scratchMB = ServerLaunch.prefillMemoryMB(gpuLimitBytes: limit, weightsBytes: weights, shares: shares)
        let facts = MemoryFacts(
            prefillMemoryMB: MLXRuntimeInstaller.serverSupportsFlag("--prefill-memory-mb") ? scratchMB : nil,
            bufferCacheMB: MLXRuntimeInstaller.serverSupportsFlag("--buffer-cache-mb") ? scratchMB : nil,
            gpuHeadroomBytes: ServerLaunch.gpuHeadroomBytes(gpuLimitBytes: limit, weightsBytes: weights),
            supportsLowMemoryWeights: supportsLowMemory,
            supportsMTPHead: MLXRuntimeInstaller.supportsMTPHead,
            expertsOnDiskShare: expertsShare,
            expertsOnDiskAuto: expertsAuto,
            layersOnDiskAuto: layersAuto
        )
        memoryFactsCache[key] = facts
        return facts
    }

    init() {
        // Profile edits are debounced into files, but `profiles` changes at
        // once; the defaults cover the global verbose-logging switch.
        pendingLaunchObservers = [
            ProfileManager.shared.$profiles.dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshPendingLaunchChange() },
            ProfileManager.shared.$assignments.dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshPendingLaunchChange() },
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshPendingLaunchChange() },
        ]
    }

    private func refreshPendingLaunchChange() {
        // Drafting turned on for the running model: its head, if missing.
        if case .running = state, let modelPath = currentModelPath {
            fetchMTPHeadIfMissing(modelPath: modelPath, profile: ProfileManager.shared.resolved(for: modelPath))
        }
        let (changed, drafterOnly) = computePendingLaunchChange()
        if changed != pendingLaunchChange { pendingLaunchChange = changed }
        if drafterOnly != pendingChangeIsDrafter { pendingChangeIsDrafter = drafterOnly }
    }

    /// Whether a restart would change the launch; drafterOnly: the only
    /// change is a drafter that has been downloaded since.
    private func computePendingLaunchChange() -> (changed: Bool, drafterOnly: Bool) {
        guard case .running = state, let modelPath = currentModelPath, modelPath != AppleSystemModel.id,
              let last = lastRestartKey else { return (false, false) }
        let profile = withLaunchTrial(ProfileManager.shared.resolved(for: modelPath), modelPath: modelPath)
        var context = launchContext(
            modelPath: modelPath, alias: currentAlias,
            drafterRepo: ServerLaunch.drafter(for: profile, available: availableDrafter(forModelPath: modelPath)),
            lowMemoryWeights: profile.lowMemoryWeights
        )
        guard ServerLaunch.restartKey(profile, context) != last else { return (false, false) }
        // A downloaded MTP head counts as a drafter too: without it (and
        // its weights in the memory sizing) the launch would be the last one.
        let hasDrafter = context.drafterRepo != nil || context.mtpHead
        context = launchContext(modelPath: modelPath, alias: currentAlias, drafterRepo: nil,
                                lowMemoryWeights: profile.lowMemoryWeights, withoutMTPHead: true)
        return (true, hasDrafter && ServerLaunch.restartKey(profile, context) == last)
    }

    /// The loaded model's sampling, from its profile as it is now, for the
    /// proxy to fill into requests that don't set it.
    func requestDefaults() -> [(key: String, json: String)] {
        guard let modelPath = launchedModelPath else { return [] }
        return ServerLaunch.requestDefaults(ProfileManager.shared.resolved(for: modelPath), maxContext: launchedMaxContext, launchedExtraArgs: launchedExtraArgs)
    }

    /// Whether switching the loaded model from profile `a` to `b` would
    /// change its real launch arguments (so a restart is needed).
    func needsRestart(modelPath: String, from a: ResolvedProfile, to b: ResolvedProfile) -> Bool {
        ServerLaunch.needsRestart(from: a, to: b, context: launchContext(
            modelPath: modelPath, alias: currentAlias, drafterRepo: availableDrafter(forModelPath: modelPath),
            // A change of the switch itself changes the flags: a restart either way.
            lowMemoryWeights: b.lowMemoryWeights
        ))
    }

    private func launchServerProcess(modelPath: String, alias: String) {
        processGeneration += 1
        isIdleUnloaded = false
        lastActivityAt = Date()
        if idleStopTimer == nil { startIdleStopTimer() }
        // Run as `python3 -m mlx_lm.server`, not pip's console script (its
        // shebang breaks on relocation and on spaces -- adr/0001). Every
        // launch setting comes from the model's profile, resolved fresh on
        // each launch; notable defaults in adr/0003-field-lessons.md.
        let profile = withLaunchTrial(ProfileManager.shared.resolved(for: modelPath), modelPath: modelPath)
        appendLog("--- profile: \(profile.profileName) ---\n")
        let context = launchContext(
            modelPath: modelPath, alias: alias,
            drafterRepo: mtpDrafterArgument(forModelPath: modelPath, profile: profile),
            lowMemoryWeights: profile.lowMemoryWeights
        )
        fetchMTPHeadIfMissing(modelPath: modelPath, profile: profile, atStart: true)
        let args = ServerLaunch.arguments(profile, context)
        if let cut = ServerLaunch.promptCacheCut(profile, context), let headroom = context.gpuHeadroomBytes {
            appendLog("--- prompt cache capped at \(Self.memory(cut.effective)) (of \(Self.memory(cut.profile)) in the profile): the model leaves \(Self.memory(max(0, headroom))) of GPU memory ---\n")
        }
        launchedArguments = args
        lastRestartKey = ServerLaunch.restartKey(profile, context)
        launchedMaxContext = context.maxContext
        launchedExtraArgs = profile.extraServerArgs
        launchedAlias = alias
        launchedModelPath = modelPath

        // Offline, unless the user's own extra arguments pick a drafter:
        // that one may be a repo id to download, as before.
        let serverProcess = ServerProcess(executable: MLXRuntimeInstaller.venvPython, arguments: args,
                                          environment: ServerLaunch.extraArgsSetDrafter(profile) ? [:] : ServerLaunch.offlineEnvironment)
        logWatch = ServerLogWatch()
        // INFO hidden by the user's own --log-level: no "Model loaded" line
        // will come, so every thread death counts as after a load.
        modelLoaded = ServerLogWatch.hidesInfo(args)
        lastPrefillProgressAt = nil
        lastResponseBytesAt = nil
        readyLine = ""
        serverProcess.onOutput = { [weak self, weak serverProcess] text in
            guard let self else { return }
            self.appendLog(text)
            guard let serverProcess, self.process === serverProcess else { return }
            self.checkForReadySignal(text, modelPath: modelPath)
            for event in self.logWatch.feed(text) {
                switch event {
                case let .generationThreadDied(reason, outOfMemory):
                    self.generationThreadDied(reason: reason, outOfMemory: outOfMemory)
                case .prefillProgress:
                    self.lastPrefillProgressAt = Date()
                case .modelLoaded:
                    self.modelLoaded = true
                case let .requestStats(stats):
                    BenchmarkRunner.serverReported(stats, modelPath: modelPath, arguments: self.launchedArguments)
                }
            }
        }
        serverProcess.onExit = { [weak self] exited in
            self?.processDidExit(exited)
        }
        process = serverProcess
        do {
            try serverProcess.run()
        } catch {
            state = .failed("failed to launch: \(error.localizedDescription)")
            process = nil
            startContinuation?.resume(throwing: error)
            startContinuation = nil
        }
    }

    /// Requests still being served by this process end on their own: their
    /// upstream connection fails, and the proxy calls endRequest() for each
    /// -- the request counters belong to requests, not to the process.
    private func processDidExit(_ proc: ServerProcess) {
        // An older process dying after a newer one was launched: the state
        // and `process` belong to the new one now.
        guard proc === process else { return }
        if case .running = state {
            if proc === terminating {
                state = .stopped
            } else {
                // A crash (Metal abort, killed for memory): an error, not a
                // quiet "Stopped" with the listener still up.
                appendLog("--- mlx_lm.server exited unexpectedly (code \(proc.terminationStatus)) ---\n")
                process = nil
                failAndStop("The model server exited unexpectedly (code \(proc.terminationStatus)) -- see the server log.")
                return
            }
        } else if case .starting = state {
            let message = "server exited during startup (code \(proc.terminationStatus))"
            state = .failed(message)
        }
        if let continuation = startContinuation {
            startContinuation = nil
            continuation.resume(throwing: NSError(
                domain: "ServerManager", code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "server exited during startup (code \(proc.terminationStatus))"]
            ))
        }
        proxyStartPending = false
        process = nil
    }

    /// Stops the model process and the public listener. Fire-and-forget:
    /// the UI flips to "Stopped" at once; a Start right after waits for the
    /// old process to actually exit before launching (launchAndWaitReady).
    func stop() {
        stopEpoch += 1
        isIdleUnloaded = false
        suspendedForImageGeneration = false
        // A pending template question goes too: Load Anyway mustn't restart it.
        unsafeTemplate = nil
        proxy.stop()
        proxyStartPending = false
        state = .stopped
        process?.terminate()
        // A start waiting for the listener (Apple's model has no process
        // whose exit would end it) ends now, or every later transition waits.
        if let pending = startContinuation {
            startContinuation = nil
            pending.resume(throwing: NSError(domain: "ServerManager", code: 4, userInfo: [NSLocalizedDescriptionKey: "the server was stopped"]))
        }
        AppleModelResponder.shared.cancelAll()
        // Its request dies with the proxy: no Switch left to press.
        ModelSwitchPrompter.shared.cancel()
    }

    /// mlx_lm.server's generation thread died (Metal out of memory, most
    /// often) while the process lives on: every request is refused at once
    /// from now on, so nothing stalls and the stall watchdog never fires.
    /// A running model is restarted -- the memory it ran out of was taken by
    /// its own caches, so a fresh process usually works again -- within
    /// `threadDeathRestarts`; otherwise it's stopped as failed, saying why.
    private func generationThreadDied(reason: String, outOfMemory: Bool) {
        let why = outOfMemory ? "the model ran out of GPU memory" : "the model's generation thread crashed: \(reason)"
        let hint = outOfMemory ? " — try a smaller model, a shorter prompt, a smaller Prompt cache in its profile, or raising the GPU memory limit" : ""
        appendLog("--- \(why) ---\n")
        if outOfMemory, let modelPath = currentModelPath {
            appendLog("--- \(Self.outOfMemoryAdvice(modelPath: modelPath)) ---\n")
        }
        switch state {
        case .starting:
            // It never served anything; loading it again would fail the same way.
            failAndStop("failed to start: \(why)\(hint)")
        case .running where !modelLoaded:
            // mlx_lm.server loads the model after its httpd is up: this is a
            // failed load, not a wedged process.
            failAndStop("failed to load the model: \(why)\(hint)")
        case .running:
            let autoRestart = UserDefaults.standard[Pref.autoRestartStallThreshold] > 0
            if autoRestart, threadDeathRestarts.take() {
                let dying = process
                Task { await restartWedgedProcess(dying, because: outOfMemory ? "running out of GPU memory" : "its generation thread died") }
            } else if autoRestart {
                failAndStop("\(why)\(hint) (stopped after \(threadDeathRestarts.limit) automatic restarts in \(Int(threadDeathRestarts.window / 60)) minutes)")
            } else {
                failAndStop("\(why)\(hint)")
            }
        default:
            break
        }
    }

    /// The full advice for a model that ran out of GPU memory, for the
    /// log: with the sysctl command where raising the limit would help.
    private static func outOfMemoryAdvice(modelPath: String) -> String {
        var advice = "use a smaller model, a shorter prompt or a smaller Prompt cache (Settings > Profiles), or raise the GPU memory limit"
        if let command = GPUFit(weightsBytes: ModelWeights.bytes(inFolder: modelPath), hardware: HardwareProbe.current())?.sysctlCommand {
            advice += ": \(command) in Terminal (it resets when the Mac restarts)"
        }
        return advice
    }

    private static func memory(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: bytes)
    }

    /// stop(), but ending in .failed with `message`: a process that can't
    /// generate must not keep taking requests.
    private func failAndStop(_ message: String) {
        stop()
        state = .failed(message)
    }

    /// Stops what earlier LLMTray runs left behind -- a model server or an
    /// image-generation runner of an LLMTray that crashed or was
    /// force-quit (only a normal quit / SIGTERM stops them), still holding
    /// its model's memory, on any port. Which processes count is
    /// OrphanScan's: only ours, never a user's own mlx_lm.server. Run at
    /// launch (before auto-start) and before every server start.
    func reapOrphans() async {
        for orphan in await Self.stopOrphans() {
            let what: String
            switch orphan.kind {
            case .modelServer: what = "model server"
            case .imageRunner: what = "image-generation runner"
            case .musicRunner: what = "music-generation runner"
            case .embedRunner: what = "embed runner"
            case .speechRunner: what = "spoken answers runner"
            case .listenRunner: what = "voice conversation listen runner"
            }
            let model = orphan.model.map { ", \($0)" } ?? ""
            let memory = ByteCountFormatter.string(fromByteCount: orphan.residentBytes, countStyle: .memory)
            appendLog("--- stopped a leftover \(what) from an earlier LLMTray run (PID \(orphan.pid)\(model), \(memory)) ---\n")
        }
    }

    /// SIGTERM, then SIGKILL after 3 s: what `ps` shows as ours and
    /// orphaned. Returns what it stopped.
    nonisolated static func stopOrphans() async -> [OrphanProcess] {
        #if APP_STORE
        // The sandbox runs no /bin/ps and lets the app see a leftover runner
        // but not signal it: none is left behind instead -- every runner
        // exits with the app (python-packages/sitecustomize.py, adr/0018 §3).
        return []
        #else
        return (try? await ProcessRunner.offMain { () -> [OrphanProcess] in
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = OrphanScan.psArguments
            let pipe = Pipe()
            ps.standardOutput = pipe
            ps.standardError = FileHandle.nullDevice
            guard (try? ps.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            let orphans = OrphanScan.orphans(inPSOutput: String(decoding: data, as: UTF8.self))
                .filter { $0.pid != getpid() }
            for orphan in orphans { kill(orphan.pid, SIGTERM) }
            for orphan in orphans {
                for _ in 0..<30 where kill(orphan.pid, 0) == 0 { usleep(100_000) }
                if kill(orphan.pid, 0) == 0 { kill(orphan.pid, SIGKILL) }
            }
            return orphans
        }) ?? []
        #endif
    }

    /// Unlike stop(), waits for the old process to exit (the replacement
    /// needs the internal port) and keeps the public listener up.
    private func terminateAndWaitForExit() async {
        guard let process, process.isRunning else { return }
        terminating = process
        process.terminate()
        await process.waitForExit()
    }

    /// For app-quit paths only (applicationWillTerminate): there's no time
    /// left to wait for a graceful SIGTERM, so signal SIGKILL directly and
    /// synchronously. The 3-second wait+SIGKILL-fallback in stop() is for
    /// the "user clicked Stop Server, app keeps running" case; this is for
    /// "the whole app is going away right now."
    func terminateImmediately() {
        proxy.stop()
        process?.killNow()
    }

    /// Lets a caller outside this type (AppDelegate's auto-start) surface
    /// a failure through the same .failed state the UI already knows how
    /// to display, for a failure that happens before there's even a
    /// process to launch (e.g. couldn't resolve which model to start).
    func reportFailure(_ message: String) {
        guard case .stopped = state else { return }
        state = .failed(message)
    }

    /// Backing the "Uninstall Runtime Data" menu item: removes the
    /// externalized venv (and, for Full installs, the copied Python
    /// framework) entirely. Deleting the app bundle itself never touches
    /// this directory (it lives outside Contents/ specifically so Sparkle
    /// updates don't wipe it) -- without an explicit way to clear it, it
    /// would just sit there forever after an uninstall.
    ///
    /// User data in the same directory -- saved chats (`sessions`) and
    /// settings profiles (`profiles`) -- is kept: it's small, and losing it
    /// to "uninstall the runtime" would be a nasty surprise (profiles would
    /// be re-migrated from the stale pre-profiles settings).
    func removeExternalRuntime() {
        stop()
        let dir = RuntimePaths.externalRuntimeDir
        let keep: Set<String> = ["sessions", "profiles", SpeedJournalStore.fileName, UsageStore.fileName]
        for item in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where !keep.contains(item) {
            try? FileManager.default.removeItem(atPath: dir + "/" + item)
        }
    }

    // Not private: ModelProxyServer's stall watchdog also writes into this
    // same log (see ProxyForwardDelegate) so a stalled/reset request shows
    // up right alongside the server's own output instead of vanishing
    // silently.
    /// The number of the log's first line: lines dropped from the front
    /// (the cap, Clear) are counted, so a line keeps its number.
    private(set) var logFirstLine = 0

    /// The log window's Clear: what's shown so far, not what comes next.
    func clearLog() {
        logFirstLine += log.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } + (log.isEmpty || log.hasSuffix("\n") ? 0 : 1)
        log = ""
    }

    func appendLog(_ text: String) {
        // Cap the retained log so a long-running server doesn't grow this
        // unbounded: whole lines dropped from the front.
        var next = log + text
        if next.count > 200_000 {
            var kept = Substring(next.suffix(150_000))
            if let newline = kept.firstIndex(of: "\n") { kept = kept[kept.index(after: newline)...] }
            logFirstLine += next.dropLast(kept.count).reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
            next = String(kept)
        }
        log = next
    }

    private func checkForReadySignal(_ chunk: String, modelPath: String) {
        guard case .starting = state else { return }
        // mlx_lm.server prints a "Starting httpd at ..." line (via werkzeug/uvicorn)
        // once it's actually accepting connections -- that's the real "ready" signal,
        // not just "process launched" (model loading can take tens of seconds).
        // Whole lines (a chunk can end mid-word), and only the server's own
        // announcement -- not any "http://" (a download URL in the log).
        readyLine += chunk
        let lines = readyLine.split(separator: "\n", omittingEmptySubsequences: false)
        readyLine = String(lines.last ?? "").suffix(512).description
        guard lines.dropLast().contains(where: { $0.contains("Starting httpd at") || $0.contains("Uvicorn running") }) else { return }

        guard !proxyStartPending else { return }
        let name = (modelPath as NSString).lastPathComponent
        let publicPort = currentPublicPort ?? 8765
        // A model switch / reload re-enters this same "ready" path while the
        // listener is already up from the first start() -- it must NOT be
        // rebound. Otherwise "Running" is only published once the listener
        // really listens: a taken public port is an error, not a Running
        // server nobody can reach.
        guard proxy.publicPort == nil else {
            markRunning(port: publicPort, model: name)
            return
        }
        proxyStartPending = true
        let owner = process
        proxy.start(publicPort: publicPort, internalPort: internalPort) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                guard owner != nil, self.process === owner, self.proxyStartPending else { return }
                self.proxyStartPending = false
                self.markRunning(port: publicPort, model: name)
            case .failure(let error):
                self.proxyFailed(port: publicPort, error: error)
            }
        }
    }

    /// Apple's on-device model (adr/0025): no process to launch -- the proxy
    /// answers its requests itself, so "running" is the public listener
    /// listening (bind failure: failed, as for a model).
    private func startAppleListener() async throws {
        if case .unavailable(let why) = AppleSystemModel.availability {
            throw NSError(domain: "ServerManager", code: 10, userInfo: [NSLocalizedDescriptionKey: why])
        }
        // Background work binds to what answers now (adr/0024).
        processGeneration += 1
        let publicPort = currentPublicPort ?? 8765
        let name = AppleSystemModel.displayName
        if proxy.publicPort != nil {
            markRunning(port: publicPort, model: name)
            return
        }
        state = .starting
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startContinuation = continuation
            proxyStartPending = true
            proxy.start(publicPort: publicPort, internalPort: internalPort) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    guard self.proxyStartPending, self.currentModelPath == AppleSystemModel.id else { return }
                    self.proxyStartPending = false
                    self.markRunning(port: publicPort, model: name)
                case .failure(let error):
                    self.proxyFailed(port: publicPort, error: error)
                }
            }
        }
    }

    /// Apple's model is the one answering (no process: nothing to unload).
    var servesAppleModel: Bool { currentModelPath == AppleSystemModel.id }

    private func markRunning(port: Int, model: String) {
        state = .running(port: port, model: model)
        ModelCatalog.shared.recordUse(currentModelPath)
        startContinuation?.resume()
        startContinuation = nil
    }

    /// The public listener couldn't bind (port taken, invalid) or died
    /// later: nothing can reach the model, so the server is failed, not
    /// Running.
    private func proxyFailed(port: Int, error: Error) {
        let message = "couldn't listen on port \(port): \(error.localizedDescription)"
        appendLog("--- \(message) ---\n")
        let continuation = startContinuation
        startContinuation = nil
        stop()
        state = .failed(message)
        continuation?.resume(throwing: NSError(domain: "ServerManager", code: 6, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    /// Called by ModelProxyServer once per request it starts handling
    /// (including the model-switch stretch ahead of an actual forward, if
    /// one's needed) -- paired 1:1 with endRequest() below. A counter, not a
    /// bool, because multiple clients can have requests in flight at once;
    /// isBusy should only drop once the *last* one finishes.
    /// `activity: false` for a bodyless probe: counted as in flight, but
    /// not as use that keeps the model from idle-unloading.
    func beginRequest(activity: Bool = true) {
        activeRequestCount += 1
        isBusy = true
        if activity { lastActivityAt = Date() }
    }

    /// Started once, lazily, on the first launchServerProcess call --
    /// left running for the app's lifetime rather than torn down between
    /// starts/stops, since checkIdleStop's own guards (state == .running,
    /// activeRequestCount == 0) already make it a no-op whenever it
    /// doesn't apply.
    private func startIdleStopTimer() {
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkIdleStop()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleStopTimer = timer
    }

    /// Advanced setting, minutes of no requests before the model is
    /// unloaded on its own -- 0 (the default) disables it. Exists so
    /// leaving a big model loaded and forgotten doesn't just sit there
    /// holding memory/battery indefinitely.
    private func checkIdleStop() {
        // Apple's model holds no memory of LLMTray's to free.
        guard case .running = state, activeRequestCount == 0, !servesAppleModel else { return }
        let minutes = UserDefaults.standard[Pref.autoStopIdleMinutes]
        guard minutes > 0, Date().timeIntervalSince(lastActivityAt) >= TimeInterval(minutes * 60) else { return }
        appendLog("--- unloading model after \(minutes) min idle (reloads automatically on the next request) ---\n")
        idleUnload()
    }

    /// Kills the model process but, unlike stop(), leaves the proxy's
    /// public-port listener running -- mlx_lm.server has no "unload the
    /// model but stay alive" mode of its own, so actually freeing its
    /// memory means killing the process, but a caller hitting the public
    /// port a minute later should see it transparently reload (via
    /// ensureModelLoaded(), from ModelProxyServer.route()) rather than a
    /// bare connection-refused because the whole proxy went down too.
    /// currentModelPath/currentAlias are deliberately left set -- that's
    /// exactly what ensureModelLoaded() reloads.
    private func idleUnload() {
        Task { await unloadModel(onlyIfIdle: true) }
    }

    /// Frees the model's memory but keeps the public listener, so the next
    /// request (in-app or external) reloads it -- idle-unload, and making
    /// room for image generation. The in-app chat stays usable. Queued like
    /// every transition, a no-op unless the model is running, and returns
    /// once the process has actually exited (its memory is free).
    func unloadModel(onlyIfIdle: Bool = false) async {
        let epoch = stopEpoch
        try? await serialized(epoch: epoch) {
            guard case .running = self.state else { return }
            // Apple's model runs on the Neural Engine, in the system: it
            // isn't in a picture's or a song's way, and stays answerable --
            // but no MLX model may load meanwhile (a switch waits).
            guard !self.servesAppleModel else {
                if !onlyIfIdle { self.suspendedForImageGeneration = true }
                return
            }
            // A request that arrived since the idle check is already
            // counted -- don't unload the model out from under it.
            guard !onlyIfIdle || self.activeRequestCount == 0 else { return }
            if !onlyIfIdle {
                // For image generation: other clients' requests finish
                // first, and new ones don't reload it meanwhile.
                self.suspendedForImageGeneration = true
                await self.waitForForwardsToDrain()
                try self.checkNotStopped(epoch)
            }
            self.isIdleUnloaded = true
            self.state = .stopped
            await self.terminateAndWaitForExit()
        }
    }

    /// Paired with beginRequest() above, for a request that completed
    /// (successfully or with a normal upstream error). `forwarded` is false
    /// for a request that never reached the model (its load failed), so it
    /// wasn't counted by acquireModel(). A forwarded one that finishes resets
    /// consecutiveStallCount: it proves the process is still doing real
    /// work, which is what should "forgive" an earlier isolated stall.
    func endRequest(forwarded: Bool = true, activity: Bool = true) {
        // Idle counts from the end of the last answer, not its start.
        if activity { lastActivityAt = Date() }
        activeRequestCount = max(0, activeRequestCount - 1)
        isBusy = activeRequestCount > 0
        guard forwarded else { return }
        consecutiveStallCount = 0
        forwardEnded()
    }

    /// Paired with beginRequest() above, for the proxy's stall watchdog
    /// specifically (ProxyForwardDelegate.finish(stalled: true)) rather
    /// than a normal completion -- same busy-indicator bookkeeping as
    /// endRequest(), plus tracks how many of these have happened in a row
    /// with nothing succeeding in between. After enough of them, the
    /// process itself is almost certainly wedged (see restartWedgedProcess's
    /// doc comment), not just one slow request, and gets restarted.
    func endRequestStalled(activity: Bool = true) {
        if activity { lastActivityAt = Date() }
        activeRequestCount = max(0, activeRequestCount - 1)
        isBusy = activeRequestCount > 0
        forwardEnded()
        consecutiveStallCount += 1

        let threshold = UserDefaults.standard[Pref.autoRestartStallThreshold]
        guard threshold > 0, consecutiveStallCount >= threshold else { return }
        consecutiveStallCount = 0
        let wedged = process
        Task { await restartWedgedProcess(wedged) }
    }

}
