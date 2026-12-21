import LLMTrayCore
import Foundation

/// Installs and upgrades the mlx-lm runtime (a Python venv with LLMTray's
/// pinned mlx-lm fork) that mlx_lm.server runs from. Split out of
/// ServerManager, which only runs the server.
/// Which commit of the mlx-lm fork the server runs: the one the app ships
/// (runtime/mlx_lm_runtime.json in the bundle), or one the user updated to
/// in the app (Application Support/runtime_pin.json -- never written into
/// the signed bundle). The user's stands until an app update ships a new
/// pin of its own.
enum RuntimePin {
    struct Pin: Equatable { let repo: String; let ref: String }

    static var bundled: Pin? { read(RuntimePaths.runtimeDir + "/mlx_lm_runtime.json") }

    private static var overridePath: String { RuntimePaths.externalRuntimeDir + "/runtime_pin.json" }

    static var current: Pin? {
        guard let bundled else { return nil }
        guard let data = FileManager.default.contents(atPath: overridePath),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ref = obj["pinned_ref"] as? String, let basedOn = obj["bundled_ref"] as? String else { return bundled }
        // Made against an older app's pin: the new app's wins.
        guard basedOn == bundled.ref else {
            try? FileManager.default.removeItem(atPath: overridePath)
            return bundled
        }
        return Pin(repo: bundled.repo, ref: ref)
    }

    static func setOverride(_ ref: String) throws {
        guard let bundled else { throw CocoaError(.fileReadCorruptFile) }
        try FileManager.default.createDirectory(atPath: RuntimePaths.externalRuntimeDir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["pinned_ref": ref, "bundled_ref": bundled.ref], options: [.prettyPrinted])
        try data.write(to: URL(fileURLWithPath: overridePath), options: .atomic)
    }

    /// pip installs a GitHub archive without git (no Command Line Tools
    /// prompt on a clean Mac).
    static func archiveURL(_ pin: Pin) -> String { "https://github.com/\(pin.repo)/archive/\(pin.ref).zip" }

    private static func read(_ path: String) -> Pin? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let repo = obj["repo"] as? String, let ref = obj["pinned_ref"] as? String else { return nil }
        return Pin(repo: repo, ref: ref)
    }
}

@MainActor
final class MLXRuntimeInstaller {
    /// Setup progress goes into the same log as the server's own output.
    private let log: @MainActor @Sendable (String) -> Void

    init(log: @escaping @MainActor @Sendable (String) -> Void) {
        self.log = log
    }

    /// What a setup or update is doing, for the server's status line (nil
    /// when it's done): "Updating the model runtime…" and pip's step.
    var status: (@MainActor (String?) -> Void)?

    /// Lives outside the app bundle (see RuntimePaths.externalRuntimeDir) so
    /// it survives Sparkle replacing Contents/ wholesale on every
    /// auto-update. Talking to the binary directly (instead of shelling out
    /// through run_server.sh every launch) skips a `pip install mlx-lm`
    /// network round-trip and a re-check of both idempotent patch scripts on
    /// every single "Start Server" click -- work that only ever needs doing
    /// once, not once per app launch (or, prior to this, once per update).
    static var venvDir: String { RuntimePaths.externalRuntimeDir + "/mlx_server_venv" }
    #if APP_STORE
    static var venvPython: String { BundledRuntime.python }
    #else
    static var venvPython: String { venvDir + "/bin/python3" }
    #endif
    // Only ever used as an existence check (pip creates it as its last
    // install step, so its presence is a reliable "setup finished" signal)
    // -- never executed directly, see ServerManager.launchServerProcess.
    private static var venvServerBinary: String { venvDir + "/bin/mlx_lm.server" }
    static var versionMarkerPath: String { venvDir + "/.llmtray_pinned_version" }

    /// Only present in the "Full" build variant (scripts/build_full_app.sh),
    /// which vendors a working venv straight into the bundle so first launch
    /// never needs the network. Reused as the *source* for the one-time
    /// external copy above rather than a copy this app ever runs from
    /// directly -- Contents/ is exactly what the next Sparkle update wipes.
    private static var bundledVenvDir: String { RuntimePaths.runtimeDir + "/.mlx_server_venv" }
    private static var bundledVenvServerBinary: String { bundledVenvDir + "/bin/mlx_lm.server" }

    /// Also Full-build-only: the self-contained Python.framework
    /// build_full_app.sh vendored to create that venv in the first place.
    /// Copied out alongside the venv so that if the external venv is ever
    /// deleted (e.g. via the "Uninstall Runtime Data" menu item) and needs
    /// recreating on a machine with no system Python 3.10+, there's still a
    /// working interpreter to recreate it with -- without that, a Full
    /// install would silently degrade into needing a system Python anyway,
    /// defeating the point of "Full" in the first place.
    private static var bundledFrameworkDir: String? {
        guard let frameworksPath = Bundle.main.privateFrameworksPath else { return nil }
        let path = frameworksPath + "/Python.framework"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
    private static var externalFrameworkDir: String { RuntimePaths.externalRuntimeDir + "/Python.framework" }

    /// Whether the installed mlx-lm has the given model architecture
    /// (models/<type>.py) -- e.g. the Gemma 4 MTP drafter's.
    /// Whether the installed mlx_lm.server takes `flag` (an older pinned
    /// runtime would refuse to start on an unknown one).
    /// The installed packages' folders: the venv's site-packages, or the
    /// App Store build's bundled packages.
    static var sitePackageDirs: [String] {
        #if APP_STORE
        return BundledRuntime.sitePackageDirs
        #else
        let lib = venvDir + "/lib"
        let pythons = (try? FileManager.default.contentsOfDirectory(atPath: lib)) ?? []
        return pythons.map { "\(lib)/\($0)/site-packages" }
        #endif
    }

    static func serverSupportsFlag(_ flag: String) -> Bool {
        sitePackageDirs.contains { dir in
            guard let text = try? String(contentsOfFile: "\(dir)/mlx_lm/server.py", encoding: .utf8) else { return false }
            return text.contains("\"\(flag)\"")
        }
    }

    /// The lookup-only tables the installed runtime declares for these
    /// model types (what --mmap-lookup-tables reads from disk): their model
    /// files and the sibling modules those import.
    static func declaredLookupTables(modelTypes: [String]) -> Set<String> {
        var names: Set<String> = []
        for dir in sitePackageDirs {
            let models = "\(dir)/mlx_lm/models"
            // A module file, or a package's files together (qwen4_exp/).
            func source(_ module: String) -> String? {
                if let text = try? String(contentsOfFile: "\(models)/\(module).py", encoding: .utf8) { return text }
                let package = "\(models)/\(module)"
                guard let files = try? FileManager.default.contentsOfDirectory(atPath: package) else { return nil }
                let texts = files.filter { $0.hasSuffix(".py") }.sorted()
                    .compactMap { try? String(contentsOfFile: "\(package)/\($0)", encoding: .utf8) }
                return texts.isEmpty ? nil : texts.joined(separator: "\n")
            }
            // A type mlx-lm loads with another model's module (qwen4_moe).
            let utils = (try? String(contentsOfFile: "\(dir)/mlx_lm/utils.py", encoding: .utf8)) ?? ""
            let types = Set(modelTypes + modelTypes.map { ModelWeights.remappedModelType($0, utilsSource: utils) })
            var modules = types
            for type in types { modules.formUnion(source(type).map(ModelWeights.importedModules(inSource:)) ?? []) }
            for module in modules { names.formUnion(source(module).map(ModelWeights.declaredLookupTables(inSource:)) ?? []) }
        }
        return names
    }

    static func supportsModelType(_ modelType: String) -> Bool {
        sitePackageDirs.contains { FileManager.default.fileExists(atPath: "\($0)/mlx_lm/models/\(modelType).py") }
    }

    /// The installed runtime can draft with `repo`: its model type, and
    /// what else it needs (Drafters.runtimeMarker).
    static func supportsDrafter(_ repo: String) -> Bool {
        guard supportsModelType(Drafters.runtimeType(repo)) else { return false }
        guard let marker = Drafters.runtimeMarker(repo) else { return true }
        return sitePackageDirs.contains { dir in
            (try? String(contentsOfFile: "\(dir)/mlx_lm/\(marker.file)", encoding: .utf8))?.contains(marker.contains) == true
        }
    }

    /// The installed mlx-lm drafts with a model's own MTP head (Qwen 3.5,
    /// model-mtp.safetensors). An older one drops the head's weights on
    /// load, so the file does no harm there, it just isn't used.
    /// The installed runtime takes recurrent_loops per request (fork #62).
    static var supportsRequestLoops: Bool { serverSupportsFlag("recurrent_loops") }

    static var supportsMTPHead: Bool {
        serverSupportsFlag("--num-draft-tokens") && sitePackageDirs.contains { dir in
            guard let text = try? String(contentsOfFile: "\(dir)/mlx_lm/generate.py", encoding: .utf8) else { return false }
            return text.contains("def mtp_generate_step(")
        }
    }

    /// Version directory name (e.g. "3.14") isn't known ahead of time, so
    /// this just looks at whatever's actually there instead of hardcoding it.
    /// The Full build's Python, once copied out (also good for mflux).
    static func externalFrameworkPython() -> String? {
        let versionsDir = externalFrameworkDir + "/Versions"
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: versionsDir) else { return nil }
        for version in versions where version != "Current" {
            let candidate = "\(versionsDir)/\(version)/bin/python\(version)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Makes the venv match the pinned mlx-lm commit: first run (from the
    /// Full build's vendored copy, or a fresh venv + pip install), or an
    /// upgrade after a new pin. Always our fork, never PyPI -- see
    /// adr/0001-mlx-runtime.md.
    /// The copy-out below, at most one at a time: app launch starts it
    /// (a Sparkle update replaces the bundle with the thin one, so the
    /// runtime must be out of it before then) and ensureReady() waits for
    /// the same one.
    private static var copyOut: Task<Bool, Error>?

    /// Copies the Full build's bundled runtime (venv + Python.framework) to
    /// Application Support when the one there is missing or for another
    /// pin. True when the external runtime is the bundled one now. Staged
    /// into *.new folders and swapped in, so an interrupted copy never
    /// passes for a working runtime.
    @discardableResult
    static func copyOutBundledRuntime(pinnedRef: String?, log: @escaping @MainActor @Sendable (String) -> Void) async throws -> Bool {
        if let running = copyOut { return try await running.value }
        let task = Task { @MainActor () throws -> Bool in
            defer { copyOut = nil }
            // The bundled venv is built for the bundled pin: not a
            // replacement for a runtime the user updated to another one.
            guard let bundled = RuntimePin.bundled?.ref, let pinnedRef = pinnedRef ?? RuntimePin.current?.ref,
                  pinnedRef == bundled, FileManager.default.fileExists(atPath: bundledVenvServerBinary) else { return false }
            let installed = try? String(contentsOfFile: versionMarkerPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            if installed == pinnedRef, FileManager.default.fileExists(atPath: venvServerBinary) { return false }
            log("--- copying the bundled runtime out of the app ---\n")
            try FileManager.default.createDirectory(atPath: RuntimePaths.externalRuntimeDir, withIntermediateDirectories: true)
            let (venvSource, venvTarget, framework, frameworkTarget) = (bundledVenvDir, venvDir, bundledFrameworkDir, externalFrameworkDir)
            // Hundreds of MB: off the main actor, the UI stays live.
            try await ProcessRunner.offMain { () -> Void in
                try Self.stagedCopy(from: venvSource, to: venvTarget)
                if let framework { try Self.stagedCopy(from: framework, to: frameworkTarget) }
            }
            if framework != nil {
                // The venv's bin/python3.X points at the *bundled* framework
                // by absolute path (how build_full_app.sh's `python -m venv`
                // made it): dangling once an update replaces the bundle.
                relinkVendoredInterpreter(newFrameworkDir: externalFrameworkDir)
                guard FileManager.default.isExecutableFile(atPath: venvPython) else {
                    throw NSError(domain: "MLXRuntimeInstaller", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "the copied runtime's Python doesn't run -- remove it (Uninstall Runtime Data) and start again",
                    ])
                }
            }
            try pinnedRef.write(toFile: versionMarkerPath, atomically: true, encoding: .utf8)
            log("--- runtime ready ---\n")
            return true
        }
        copyOut = task
        return try await task.value
    }

    /// `source` copied to `target` via `target.new`, then swapped in.
    nonisolated private static func stagedCopy(from source: String, to target: String) throws {
        let fm = FileManager.default
        let staging = target + ".new"
        try? fm.removeItem(atPath: staging)
        try fm.copyItem(atPath: source, toPath: staging)
        if fm.fileExists(atPath: target) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: target), withItemAt: URL(fileURLWithPath: staging))
        } else {
            try fm.moveItem(atPath: staging, toPath: target)
        }
    }

    /// The Full build: the runtime ships inside the app (nothing to
    /// download, no Python needed).
    #if APP_STORE
    static var isFullBuild: Bool { true }
    #else
    static var isFullBuild: Bool { FileManager.default.fileExists(atPath: bundledVenvServerBinary) }
    #endif

    /// The runtime for the current pin is set up (what ensureReady checks
    /// first).
    static var isReady: Bool {
        #if APP_STORE
        return FileManager.default.isExecutableFile(atPath: BundledRuntime.python)
        #else
        guard let pin = RuntimePin.current?.ref,
              let installed = try? String(contentsOfFile: versionMarkerPath, encoding: .utf8) else { return false }
        return installed.trimmingCharacters(in: .whitespacesAndNewlines) == pin
            && FileManager.default.fileExists(atPath: venvServerBinary)
        #endif
    }

    /// The setup running now, whoever started it (the first-run wizard, a
    /// Start): a second caller waits for it instead of running pip into
    /// the same venv at the same time.
    private static var setup: Task<Void, Error>?

    /// A setup is running (the wizard's, a Start's).
    static var isSettingUp: Bool { setup != nil }

    /// `body` once no other setup or runtime update runs, and none starts
    /// until it's done: two pips never work on the venv at once. (Nothing
    /// awaits between the wait and taking the slot.)
    static func exclusively(_ body: @escaping @MainActor () async throws -> Void) async throws {
        while let running = setup { _ = try? await running.value }
        let task = Task { @MainActor in
            defer { setup = nil }
            try await body()
        }
        setup = task
        try await task.value
    }

    /// A caller arriving while another setup runs waits for it; install()
    /// then finds the runtime ready and returns at once.
    func ensureReady() async throws {
        #if APP_STORE
        // Inside the bundle, installed with it: nothing to set up.
        return
        #else
        try await Self.exclusively { try await self.install() }
        #endif
    }

    private func install() async throws {
        guard let pin = RuntimePin.current else {
            throw NSError(
                domain: "MLXRuntimeInstaller", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "could not read mlx_lm_runtime.json"]
            )
        }
        let pinnedRef = pin.ref
        let pinnedRuntimeGitURL = RuntimePin.archiveURL(pin)
        let targetVersion = pinnedRef

        // The marker is only ever written after a fully successful install
        // (see the two write sites below), so its presence -- not just the
        // venv directory's -- is what distinguishes "ready" or "just needs
        // a version bump" from "leftover half-built venv from a prior
        // crashed attempt."
        let installedVersion = try? String(contentsOfFile: Self.versionMarkerPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if FileManager.default.fileExists(atPath: Self.venvServerBinary), installedVersion == targetVersion {
            return
        }

        try FileManager.default.createDirectory(
            atPath: RuntimePaths.externalRuntimeDir, withIntermediateDirectories: true
        )
        let title = installedVersion == nil
            ? NSLocalizedString("Setting up the model runtime…", comment: "server status while the mlx-lm runtime installs")
            : NSLocalizedString("Updating the model runtime…", comment: "server status while the mlx-lm runtime updates")
        status?(title)
        defer { status?(nil) }

        // Full build: the bundle's venv (built for this exact pin by the
        // same build_full_app.sh run) is copied out -- local, no network,
        // no git -- also after a pin bump (the update brought a new one).
        if try await Self.copyOutBundledRuntime(pinnedRef: pinnedRef, log: log) {
            return
        }

        log("--- first run: setting up mlx-lm runtime (this can take a minute) ---\n")

        if FileManager.default.fileExists(atPath: Self.venvDir), installedVersion == nil {
            // No marker means the previous attempt at this exact venv never
            // finished (e.g. it was created with an incompatible Python and
            // the mlx-lm install inside it failed) -- venv creation is
            // cheap, so start clean rather than trying to patch up a
            // half-working one. A venv WITH a marker just needs the pip
            // install/patch steps below re-run against the new version, not
            // a full recreation.
            try? FileManager.default.removeItem(atPath: Self.venvDir)
        }

        if !FileManager.default.fileExists(atPath: Self.venvDir) {
            let vendored = Self.externalFrameworkPython().map { [$0] } ?? []
            guard let python = await PythonLocator.findModern(preferring: vendored) else {
                throw NSError(
                    domain: "MLXRuntimeInstaller", code: 2,
                    userInfo: [NSLocalizedDescriptionKey:
                        "No Python 3.10+ found. Install one from python.org or via Homebrew (https://brew.sh), then try Start Server again."]
                )
            }
            try await ProcessRunner.run(python, ["-m", "venv", Self.venvDir], log: log)
            // -m pip, not the pip console-script directly -- same
            // shebang-can't-survive-relocation-or-spaces reasoning as
            // ServerManager.launchServerProcess.
            try await ProcessRunner.run(Self.venvPython, ["-m", "pip", "install", "--quiet", "--upgrade", "pip"], log: log)
        }
        // --force-reinstall: pip won't otherwise treat a git URL as newer
        // than an already-satisfied "mlx-lm" (e.g. picking up a bumped pin).
        // With pip's step on the status line: a fork download and a
        // reinstall of its dependencies take a minute or two.
        log("--- installing mlx-lm \(pinnedRef.prefix(7)) ---\n")
        try await PipProgress.install(Self.venvPython, ["--force-reinstall", pinnedRuntimeGitURL]) { [status, log] detail in
            status?(title + " " + detail)
            log(detail + "\n")   // the setup wizard follows the log
        }
        try targetVersion.write(toFile: Self.versionMarkerPath, atomically: true, encoding: .utf8)
        log("--- runtime ready ---\n")
    }

    /// Re-points the copied venv's interpreter symlinks (and pyvenv.cfg) at
    /// the copied framework, matched by the "Python.framework/" suffix of
    /// the old target -- it was created on the build machine. Without it the
    /// venv breaks once the next update removes the original app.
    /// adr/0001-mlx-runtime.md.
    private static func relinkVendoredInterpreter(newFrameworkDir: String) {
        if let binEntries = try? FileManager.default.contentsOfDirectory(atPath: Self.venvDir + "/bin") {
            for entry in binEntries {
                let path = Self.venvDir + "/bin/" + entry
                // Relative (build_full_app.sh makes it so, for codesign):
                // resolved from the link's own folder, not the cwd.
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { continue }
                let resolved = target.hasPrefix("/") ? target
                    : (URL(fileURLWithPath: Self.venvDir + "/bin").appendingPathComponent(target).standardizedFileURL.path)
                guard !FileManager.default.fileExists(atPath: resolved),
                      let range = target.range(of: "Python.framework/") else { continue }
                let newTarget = newFrameworkDir + "/" + target[range.upperBound...]
                try? FileManager.default.removeItem(atPath: path)
                try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: newTarget)
            }
        }
        // pyvenv.cfg's home/executable/command fields aren't what actually
        // gets executed (bin/python3.X above is), but leaving them pointing
        // at a now-deleted path would confuse any tooling that does read it.
        // Same suffix-based approach: a regex matching "<anything non-space>
        // ending in Python.framework/" rather than a known literal prefix.
        let cfgPath = Self.venvDir + "/pyvenv.cfg"
        if let cfg = try? String(contentsOfFile: cfgPath, encoding: .utf8),
           let regex = try? NSRegularExpression(pattern: #"\S*Python\.framework/"#) {
            let fullRange = NSRange(cfg.startIndex..., in: cfg)
            let replacement = NSRegularExpression.escapedTemplate(for: newFrameworkDir + "/")
            let fixed = regex.stringByReplacingMatches(in: cfg, range: fullRange, withTemplate: replacement)
            try? fixed.write(toFile: cfgPath, atomically: true, encoding: .utf8)
        }
    }
}
