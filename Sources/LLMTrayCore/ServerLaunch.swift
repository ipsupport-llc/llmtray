import Foundation

/// Builds mlx_lm.server's argument list from a resolved profile.
///
/// Pure, so the launch path is unit-testable; ServerManager supplies the
/// model-derived facts (`disallowQuantizedKV`, the drafter repo) and runs
/// the process.
public enum ServerLaunch {
    public struct Context: Equatable, Sendable {
        public var modelPath: String
        public var internalPort: Int
        public var alias: String
        /// The model reuses KV across layers (Gemma 4 E2B/E4B,
        /// `num_kv_shared_layers > 0`); quantized KV crashes it, so KV
        /// quantization is forced off whatever the profile says.
        public var disallowQuantizedKV: Bool
        /// `--draft-model` value, already decided by the caller (profile's
        /// `mtpDrafter`, a known drafter for this model, runtime support).
        public var drafterRepo: String?
        /// The available drafter is a DFlash block drafter: the runtime drafts
        /// with one only over a KV cache it doesn't quantize, so a launch
        /// with it leaves --kv-bits out (with --kv-bits it loads the
        /// drafter and never drafts).
        public var blockDrafter: Bool = false
        /// The model folder has its own MTP head (`model-mtp.safetensors`,
        /// Qwen 3.5) and the runtime uses it: the server drafts with it
        /// unless the profile turns `mtpDrafter` off.
        public var mtpHead: Bool
        /// The model's trained context length, if known: caps the
        /// server-side `--max-tokens` default (Default is shared across
        /// models, so its max_tokens may be sized for a bigger one).
        public var maxContext: Int?
        /// Global diagnostics setting (Settings > Server), not per profile.
        public var verboseLogging: Bool
        /// `--prefill-memory-mb`: what a prefill chunk's attention scores may
        /// take (the runtime shrinks the chunk as the context grows); nil
        /// when the runtime has no such flag or the GPU limit isn't known.
        public var prefillMemoryMB: Int?
        /// `--buffer-cache-mb`: MLX's cache of freed buffers, the prefill
        /// chunk's share -- not on top of it: what it caches is that scratch,
        /// freed (the next chunk reuses its buffers; in decoding there's no
        /// chunk). Uncapped, a draft model's buffers of a new size every step
        /// piled up to ~4 GB and a 24 GB Mac swapped. nil when the runtime
        /// has no such flag.
        public var bufferCacheMB: Int?
        /// GPU memory the model leaves: the GPU limit less its weights
        /// (gpuHeadroomBytes); caps the prompt cache (promptCacheBytes). nil
        /// when the GPU limit isn't known -- the profile's size then.
        public var gpuHeadroomBytes: Int64?

        /// How the memory beside the weights is shared out (Settings >
        /// Server > Memory).
        public var memoryShares: MemoryShares
        /// The runtime has --mmap-lookup-tables and --lazy-towers.
        public var supportsLowMemoryWeights: Bool
        /// `--experts-on-disk`: the share of routed experts kept in memory
        /// (Settings > Server > Experimental, a MoE model that doesn't fit).
        public var expertsOnDiskShare: Double?
        /// `--experts-on-disk auto` (a runtime that has it, the same
        /// switch, a MoE model): the runtime checks the free memory as the
        /// model loads and while it runs, and leaves on disk the experts
        /// that don't fit -- none if all do. Takes the place of
        /// expertsOnDiskShare in the arguments.
        public var expertsOnDiskAuto: Bool
        /// `--layers-on-disk auto` (same runtime and switch): for a model
        /// bigger than the GPU memory only -- reading layers each token is
        /// far slower than letting macOS make room for one that fits.
        public var layersOnDiskAuto: Bool
        /// A looped model's own loop count (Dory 1.0: 2, Dory 2.0: 4), on a runtime with
        /// --recurrent-loops; nil otherwise.
        public var modelLoops: Int?

        public init(modelPath: String, internalPort: Int, alias: String, disallowQuantizedKV: Bool, drafterRepo: String?, maxContext: Int? = nil, verboseLogging: Bool = false,
                    prefillMemoryMB: Int? = nil, bufferCacheMB: Int? = nil, gpuHeadroomBytes: Int64? = nil,
                    memoryShares: MemoryShares = .default, supportsLowMemoryWeights: Bool = false, mtpHead: Bool = false,
                    expertsOnDiskShare: Double? = nil, expertsOnDiskAuto: Bool = false, layersOnDiskAuto: Bool = false,
                    modelLoops: Int? = nil) {
            self.expertsOnDiskShare = expertsOnDiskShare
            self.expertsOnDiskAuto = expertsOnDiskAuto
            self.layersOnDiskAuto = layersOnDiskAuto
            self.modelLoops = modelLoops
            self.modelPath = modelPath
            self.internalPort = internalPort
            self.alias = alias
            self.disallowQuantizedKV = disallowQuantizedKV
            self.drafterRepo = drafterRepo
            self.maxContext = maxContext
            self.verboseLogging = verboseLogging
            self.prefillMemoryMB = prefillMemoryMB
            self.bufferCacheMB = bufferCacheMB
            self.gpuHeadroomBytes = gpuHeadroomBytes
            self.memoryShares = memoryShares
            self.supportsLowMemoryWeights = supportsLowMemoryWeights
            self.mtpHead = mtpHead
        }
    }

    /// How the GPU memory the weights leave is shared out: a margin kept
    /// free (activations, Metal's own), then of the rest a share for the
    /// prompt cache and one for a prefill chunk's scratch; what neither takes
    /// holds the live KV cache and a checkpoint's copy (both at a half ran a
    /// 35K-token prefill out of memory with a 5 GB cache). Settings > Server.
    public struct MemoryShares: Equatable, Sendable {
        public var marginMB: Int
        public var promptCachePercent: Int
        public var prefillPercent: Int

        public init(marginMB: Int, promptCachePercent: Int, prefillPercent: Int) {
            self.marginMB = max(0, marginMB)
            self.promptCachePercent = min(max(0, promptCachePercent), 100)
            // Together at most 90%: the live cache needs some of it.
            self.prefillPercent = min(max(0, prefillPercent), max(0, 90 - self.promptCachePercent))
        }

        public static let `default` = MemoryShares(marginMB: 1536, promptCachePercent: 40, prefillPercent: 20)

        var marginBytes: Int64 { Int64(marginMB) * 1_048_576 }
    }

    /// The default margin, for callers without shares of their own.
    static var memoryMargin: Int64 { MemoryShares.default.marginBytes }

    /// GPU memory left beside the model's weights (negative: they don't
    /// fit); nil when the GPU limit isn't known.
    /// Memory beside resident weights for the KV cache and a prompt's work
    /// when experts are on disk.
    public static let expertsOnDiskReserveBytes: Int64 = 5 << 29   // 2.5 GB

    /// `--experts-on-disk`: the share of a MoE model's routed experts kept in
    /// memory so the rest of it, the margin and a reserve for its work fit
    /// the GPU limit, in 5% steps, 10-90%. nil when it fits as it is (no
    /// reason to read from disk), isn't MoE, or doesn't fit even with 10%.
    public static func expertsOnDiskShare(gpuLimitBytes: UInt64?, weightsBytes: Int64, expertBytes: Int64,
                                          shares: MemoryShares = .default) -> Double? {
        guard expertBytes > 0, let limit = gpuLimitBytes,
              let headroom = gpuHeadroomBytes(gpuLimitBytes: limit, weightsBytes: weightsBytes),
              headroom < GPUFit.tightHeadroomBytes else { return nil }
        let room = Int64(clamping: limit) - (weightsBytes - expertBytes) - shares.marginBytes - expertsOnDiskReserveBytes
        let share = (Double(room) / Double(expertBytes) * 20).rounded(.down) / 20
        guard share >= 0.1 else { return nil }
        return min(0.9, share)
    }

    /// The weights a model keeps in GPU memory when the runtime may leave
    /// layers on disk: all of them if they fit beside the margin and the
    /// reserve, else what does (for sizing the prefill and the cache).
    public static func residentWeightsBytes(gpuLimitBytes: UInt64?, weightsBytes: Int64,
                                            shares: MemoryShares = .default) -> Int64 {
        guard let limit = gpuLimitBytes else { return weightsBytes }
        let room = Int64(clamping: limit) - shares.marginBytes - expertsOnDiskReserveBytes
        return max(0, min(weightsBytes, room))
    }

    public static func gpuHeadroomBytes(gpuLimitBytes: UInt64?, weightsBytes: Int64) -> Int64? {
        gpuLimitBytes.map { Int64(clamping: $0) - weightsBytes }
    }

    /// The prefill chunk's memory: its share of what the GPU limit leaves
    /// beside the weights and the margin, 256 MB to 4 GB (a long prompt with
    /// a fixed big chunk ran a 26B model out of memory at a 30K offset).
    public static func prefillMemoryMB(gpuLimitBytes: UInt64?, weightsBytes: Int64, shares: MemoryShares = .default) -> Int? {
        guard let gpuLimitBytes else { return nil }
        let free = Int64(clamping: gpuLimitBytes) - weightsBytes - shares.marginBytes
        return min(4096, max(256, Int(free * Int64(shares.prefillPercent) / 100 / 1_048_576)))
    }

    /// `--prompt-cache-bytes`: the profile's size, but at most its share of
    /// what the model leaves beside the margin. The cached KV lives in GPU
    /// memory too -- a 4 GB cache beside a model that leaves 1.2 GB ran a
    /// 20K-token prefill out of memory. 0 when nothing's left: the runtime
    /// then drops cached prompts as each new request comes in (0 is a cap
    /// of 0 bytes there, not "unlimited").
    public static func promptCacheBytes(profileMB: Int, gpuHeadroomBytes: Int64?, shares: MemoryShares = .default) -> Int64 {
        let profile = Int64(max(0, profileMB)) * 1_048_576
        guard let gpuHeadroomBytes else { return profile }
        return min(profile, max(0, (gpuHeadroomBytes - shares.marginBytes) * Int64(shares.promptCachePercent) / 100))
    }

    /// `--decode-concurrency`: the profile's (1...16), fewer when the GPU
    /// memory beside the weights and the margin is short -- every running
    /// request holds its own context (adr/0021): under 2 GB one, under 4 GB
    /// at most two.
    public static func concurrentRequests(profile: Int, gpuHeadroomBytes: Int64?, shares: MemoryShares = .default) -> Int {
        let n = min(16, max(1, profile))
        guard let gpuHeadroomBytes else { return n }
        let free = gpuHeadroomBytes - shares.marginBytes
        if free < 2 * 1_073_741_824 { return 1 }
        if free < 4 * 1_073_741_824 { return min(n, 2) }
        return n
    }

    /// The concurrency flags a launch gets (adr/0021): always said, 1
    /// included -- left out, the runtime's default (32) applied -- and the
    /// prompt batch at most as large, since the runtime takes the larger of
    /// the two as the batch. The user's own in the extra arguments win; a
    /// decode-concurrency of theirs still gets a matching prompt batch.
    static func concurrencyArguments(_ p: ResolvedProfile, _ c: Context) -> [String] {
        let ownPrompt = extraArgsSet("--prompt-concurrency", p)
        let n: Int
        if extraArgsSet("--decode-concurrency", p) {
            guard !ownPrompt, let own = extraArgValue("--decode-concurrency", p).flatMap(Int.init), own > 0 else { return [] }
            return ["--prompt-concurrency", String(min(own, 8))]
        } else {
            n = concurrentRequests(profile: p.decodeConcurrency, gpuHeadroomBytes: c.gpuHeadroomBytes, shares: c.memoryShares)
        }
        return ["--decode-concurrency", String(n)] + (ownPrompt ? [] : ["--prompt-concurrency", String(min(n, 8))])
    }

    /// A flag's value in the profile's extra arguments (`--x v` or `--x=v`).
    static func extraArgValue(_ flag: String, _ p: ResolvedProfile) -> String? {
        argValue(flag, in: p.extraServerArgs.split(separator: " ").map(String.init))
    }

    /// A flag's value in launch arguments, `--x v` or `--x=v` (the last one
    /// given, as the runtime's parser takes it).
    public static func argValue(_ flag: String, in args: [String]) -> String? {
        var found: String?
        for (i, part) in args.enumerated() {
            if part == flag, i + 1 < args.count { found = args[i + 1] }
            if part.hasPrefix(flag + "=") { found = String(part.dropFirst(flag.count + 1)) }
        }
        return found
    }

    /// The prompt cache a launch gets when the GPU memory cuts it below the
    /// profile's (for the launch log); nil when it doesn't, or when the
    /// profile's extra arguments set `--prompt-cache-bytes` themselves.
    public static func promptCacheCut(_ p: ResolvedProfile, _ c: Context) -> (effective: Int64, profile: Int64)? {
        guard !extraArgsSetPromptCache(p) else { return nil }
        let profile = Int64(max(0, p.promptCacheMB)) * 1_048_576
        let effective = promptCacheBytes(profileMB: p.promptCacheMB, gpuHeadroomBytes: c.gpuHeadroomBytes, shares: c.memoryShares)
        return effective < profile ? (effective, profile) : nil
    }

    /// The user's own `--prompt-cache-bytes` (extra arguments) wins.
    static func extraArgsSetPromptCache(_ p: ResolvedProfile) -> Bool {
        extraArgsSet("--prompt-cache-bytes", p)
    }

    /// `--prompt-cache-size`: how many cached prompts the server keeps. Its
    /// default, 10, evicted useful checkpoints -- each request stores
    /// several (system, user, junction), and an agent runs a few
    /// conversations side by side. The byte cap (promptCacheBytes, already
    /// sized to the free GPU memory) is the real limit; the count only has
    /// to not evict first.
    static let promptCacheEntries = 64

    /// Whether the profile's extra arguments set `flag`, as `--x v` or `--x=v`.
    static func extraArgsSet(_ flag: String, _ p: ResolvedProfile) -> Bool {
        p.extraServerArgs.split(separator: " ").contains { $0 == flag || $0.hasPrefix(flag + "=") }
    }

    public static func arguments(_ p: ResolvedProfile, _ c: Context) -> [String] {
        var args = [
            "-m", "mlx_lm.server",
            "--model", c.modelPath, "--port", String(c.internalPort),
            "--prefill-step-size", String(p.prefillStepSize),
            // Server-side sampling defaults: mlx_lm.server uses these only
            // for request fields the client didn't send. Only a fallback:
            // the proxy fills the same fields from the profile's current
            // values into every request (requestDefaults), so changing them
            // never needs a restart (see withoutSampling). Without them the
            // server default is temp 0 (greedy).
            "--temp", String(p.temperature),
            "--top-p", String(p.topP),
            "--max-tokens", String(min(p.maxTokens, c.maxContext ?? p.maxTokens)),
        ]
        if !extraArgsSetPromptCache(p) {
            args += ["--prompt-cache-bytes", String(promptCacheBytes(profileMB: p.promptCacheMB, gpuHeadroomBytes: c.gpuHeadroomBytes, shares: c.memoryShares))]
        }
        // No runtime check: upstream mlx-lm added it together with
        // --prompt-cache-bytes (#906), which every launch already passes.
        if !extraArgsSet("--prompt-cache-size", p) {
            args += ["--prompt-cache-size", String(promptCacheEntries)]
        }
        if p.topK > 0 {
            args += ["--top-k", String(p.topK)]
        }
        let kvBits = c.disallowQuantizedKV || (c.drafterRepo != nil && c.blockDrafter) ? 0 : p.kvBits
        if kvBits > 0 {
            args += ["--kv-bits", String(kvBits), "--kv-group-size", String(p.kvGroupSize),
                     "--quantized-kv-start", String(p.quantizedKVStart)]
        }
        args += concurrencyArguments(p, c)
        if !c.alias.isEmpty {
            args += ["--model-alias", c.alias]
        }
        if let drafter = c.drafterRepo {
            args += ["--draft-model", drafter]
        }
        // Said either way: a head that has just been downloaded changes the
        // launch, so a restart is offered (pendingLaunchChange). 3: the most
        // drafts per step; the runtime picks 0...3 by what's fastest.
        // Not with a drafter model: that one is drafted with instead.
        if c.mtpHead, c.drafterRepo == nil, !extraArgsSetDrafter(p), !extraArgsSet("--num-draft-tokens", p) {
            args += ["--num-draft-tokens", p.mtpDrafter ? "3" : "0"]
        }
        if p.lowMemoryWeights, c.supportsLowMemoryWeights {
            args += ["--mmap-lookup-tables", "--lazy-towers"]
        }
        if c.verboseLogging {
            args += ["--log-level", "DEBUG"]
        }
        if let mb = c.prefillMemoryMB, !p.extraServerArgs.contains("--prefill-memory-mb") {
            args += ["--prefill-memory-mb", String(mb)]
        }
        if let mb = c.bufferCacheMB, !p.extraServerArgs.contains("--buffer-cache-mb") {
            args += ["--buffer-cache-mb", String(mb)]
        }
        // The model's own count isn't passed: the same launch as "Model's own".
        if let own = c.modelLoops, (1...4).contains(p.recurrentLoops), p.recurrentLoops != own,
           !extraArgsSet("--recurrent-loops", p) {
            args += ["--recurrent-loops", String(p.recurrentLoops)]
        }
        if c.expertsOnDiskAuto {
            args += ["--experts-on-disk", "auto"]
        } else if let share = c.expertsOnDiskShare {
            args += ["--experts-on-disk", String(format: "%.2f", share)]
        }
        if c.layersOnDiskAuto {
            args += ["--layers-on-disk", "auto"]
        }
        args += p.extraServerArgs.split(separator: " ").map(String.init)
        // The model process listens on this Mac only, whatever the extra
        // arguments say (the last --host wins): other devices come through
        // the proxy -- its model list, switching and API key.
        args += ["--host", "127.0.0.1"]
        return args
    }

    /// The `--draft-model` a profile gets on a model whose usable drafter
    /// (known for the model *and* supported by the runtime) is
    /// `available`: none if the profile turns the drafter off, or if its
    /// own extra arguments already pick one.
    public static func drafter(for p: ResolvedProfile, available: String?) -> String? {
        guard p.mtpDrafter, !extraArgsSetDrafter(p) else { return nil }
        return available
    }

    /// What a launch does about the model's MTP drafter.
    public enum DrafterPlan: Equatable, Sendable {
        /// Nothing: no drafter is known for the model, the profile turns it
        /// off, or its own extra arguments pick one.
        case none
        /// Known, but the installed runtime can't load it (an older pinned
        /// mlx-lm would fail the whole start): Check for Updates.
        case runtimeTooOld
        /// In the hub cache: `--draft-model` gets its snapshot folder, so
        /// the start needs no network.
        case use(folder: String)
        /// Not downloaded yet: start without it (never wait on the network)
        /// and fetch `repo` in the background for a later start.
        case startWithoutAndDownload(repo: String)
    }

    /// The drafter decision for a launch: `knownRepo` is the model's
    /// drafter (ModelDiscovery), `localSnapshot` its folder in the hub
    /// cache if it's complete there.
    public static func drafterPlan(for p: ResolvedProfile, knownRepo: String?, runtimeSupports: Bool, localSnapshot: String?) -> DrafterPlan {
        guard let repo = knownRepo, p.mtpDrafter, !extraArgsSetDrafter(p) else { return .none }
        guard runtimeSupports else { return .runtimeTooOld }
        if let folder = localSnapshot { return .use(folder: folder) }
        return .startWithoutAndDownload(repo: repo)
    }

    /// The drafter to fetch along with a freshly downloaded model: its
    /// known repo, when the profile the model runs under wants it and it
    /// isn't in the hub cache yet. The runtime isn't asked -- one that can't
    /// load it yet may be updated before the model's first start.
    public static func drafterToFetch(with p: ResolvedProfile, knownRepo: String?, cached: Bool) -> String? {
        guard let repo = knownRepo, !cached, p.mtpDrafter, !extraArgsSetDrafter(p) else { return nil }
        return repo
    }

    /// Environment for the model server: it never goes to the network (the
    /// model is a local folder, the drafter its cached snapshot), so a start
    /// works offline and never waits on the Hub.
    public static let offlineEnvironment: [String: String] = [
        "HF_HUB_OFFLINE": "1",
        "HF_DATASETS_OFFLINE": "1",
        "TRANSFORMERS_OFFLINE": "1",
    ]

    /// Whether moving a running model from one resolved profile to another
    /// changes its actual launch arguments (so the server must restart).
    /// `context` is the model's real one (KV-shared guard, context cap);
    /// its `drafterRepo` is the drafter *available* to the model, applied
    /// per profile via `drafter(for:available:)` -- so a KV or drafter
    /// difference that doesn't apply to this model restarts nothing.
    public static func needsRestart(from a: ResolvedProfile, to b: ResolvedProfile, context: Context) -> Bool {
        var ca = context, cb = context
        ca.drafterRepo = drafter(for: a, available: context.drafterRepo)
        cb.drafterRepo = drafter(for: b, available: context.drafterRepo)
        return restartKey(a, ca) != restartKey(b, cb)
    }

    /// What decides whether a running server must restart: its arguments
    /// without the generated sampling flags (sampling reaches it with every
    /// request, requestDefaults), but with the profile's extra arguments
    /// whole -- a sampling flag the user put there is a launch setting.
    public static func restartKey(_ p: ResolvedProfile, _ c: Context) -> [String] {
        var generated = p
        generated.extraServerArgs = ""
        // What `arguments` leaves out for the user's own flags stays out;
        // the head's weights still load only at a start: marked apart.
        var c = c
        let head = c.mtpHead
        if extraArgsSet("--num-draft-tokens", p) || extraArgsSetDrafter(p) { c.mtpHead = false }
        if extraArgsSet("--recurrent-loops", p) { c.modelLoops = nil }
        // The concurrency flags as the real launch has them (the user's own
        // extra arguments decide them, which `generated` no longer has).
        return withoutConcurrency(withoutSampling(arguments(generated, c))) + concurrencyArguments(p, c)
            + p.extraServerArgs.split(separator: " ").map(String.init)
            + (head ? ["#mtp-head"] : [])
    }

    static func withoutConcurrency(_ args: [String]) -> [String] {
        var out: [String] = []
        var skip = false
        for a in args {
            if skip { skip = false; continue }
            if a == "--decode-concurrency" || a == "--prompt-concurrency" { skip = true; continue }
            out.append(a)
        }
        return out
    }

    /// The sampling flags `arguments` sets; each takes one value.
    static let samplingFlags: Set<String> = ["--temp", "--top-p", "--top-k", "--max-tokens"]

    /// `args` without the sampling flags and their values: what decides
    /// whether a running server must restart. Sampling reaches it with
    /// every request anyway (requestDefaults).
    public static func withoutSampling(_ args: [String]) -> [String] {
        var out: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if samplingFlags.contains(arg) { skipNext = true; continue }
            out.append(arg)
        }
        return out
    }

    /// The request fields the proxy fills from the profile when a client
    /// didn't send them, as JSON literals -- the same values `arguments`
    /// gives the server, but current, not as of the last launch.
    /// `launchedExtraArgs`: the extra arguments the running server was
    /// started with (default: the profile's), since those are what it uses.
    public static func requestDefaults(_ p: ResolvedProfile, maxContext: Int?, launchedExtraArgs: String? = nil) -> [(key: String, json: String)] {
        func number(_ d: Double) -> String { d.isFinite ? String(d) : "0" }
        // A sampling flag in the profile's extra arguments is the server's
        // default then, as before: not overridden per request.
        let extra = Set((launchedExtraArgs ?? p.extraServerArgs).split(separator: " ").map {
            String($0.split(separator: "=", maxSplits: 1).first ?? $0)   // --temp=0.2 too
        })
        let flag = ["temperature": "--temp", "top_p": "--top-p", "max_tokens": "--max-tokens", "top_k": "--top-k"]
        let fields: [(key: String, json: String)] = [
            ("temperature", number(p.temperature)),
            ("top_p", number(p.topP)),
            ("max_tokens", String(min(p.maxTokens, maxContext ?? p.maxTokens))),
            // 0 too (= off): left out, the launch-time --top-k would apply.
            ("top_k", String(max(0, p.topK))),
        ]
        return fields.filter { !extra.contains(flag[$0.key] ?? "") }
    }

    /// Whether the user's own extra arguments already choose a drafter,
    /// which then wins over the automatic one.
    public static func extraArgsSetDrafter(_ p: ResolvedProfile) -> Bool {
        p.extraServerArgs.contains("--draft-model")
    }
}

/// Auto-tune's choices (BenchmarkRunner), testable.
public enum AutoTune {
    /// Of the measured (requests at once, total tokens/s), the fewest that
    /// reach 90% of the best total: more only add memory for a few percent.
    public static func concurrencyChoice(_ measured: [(Int, Double)]) -> Int? {
        guard let best = measured.map(\.1).max(), best > 0 else { return nil }
        return measured.filter { $0.1 >= best * 0.9 }.map(\.0).min()
    }
}
