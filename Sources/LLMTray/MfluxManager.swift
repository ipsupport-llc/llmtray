import AppKit
import Foundation
import LLMTrayCore

/// Which GPTQ-corrected Z-Image-Turbo checkpoint mflux drives. Unlike
/// mflux's own stock `--quantize N` (naive round-to-nearest, quantized
/// on-device from the full-precision checkpoint every time), these are
/// pre-quantized with Hessian-corrected GPTQ (see
/// github.com/rromenskyi/quant-ternary/tree/main/zimage-quant) and
/// published ready-to-use on HF -- downloadModel() pulls the finished
/// MLX checkpoint directly, no on-device quantization pass needed at all.
enum ImageGenModel: String, CaseIterable, Identifiable, Codable {
    case gptq8bit
    case gptq4bit
    case gptqMixed
    /// FLUX.2 klein 4B (Apache 2.0): generates and also edits an image
    /// (edit_image). Text encoder 8-bit (its 27 used layers), transformer
    /// GPTQ 4-bit (quant-ternary flux2-quant).
    case klein4b

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gptq8bit: return NSLocalizedString("Z-Image Turbo — GPTQ 8-bit", comment: "")
        case .gptq4bit: return NSLocalizedString("Z-Image Turbo — GPTQ 4-bit", comment: "")
        case .gptqMixed: return NSLocalizedString("Z-Image Turbo — GPTQ mixed (recommended)", comment: "")
        case .klein4b: return NSLocalizedString("FLUX.2 klein 4B — generate and edit", comment: "")
        }
    }

    /// Exact sizes -- these are fixed published checkpoints, not an
    /// on-device quantization pass, so unlike the old mflux-native path
    /// these numbers are measured facts, not estimates.
    var approximateDownloadDescription: String {
        switch self {
        case .gptq8bit: return "~10GB"
        case .gptq4bit: return "~5.5GB"
        case .gptqMixed: return "~6.3GB"
        case .klein4b: return "~5.3GB"
        }
    }

    var summary: String {
        switch self {
        case .gptq8bit: return NSLocalizedString("Highest fidelity, largest download -- a correctness baseline you can trust.", comment: "")
        case .gptq4bit: return NSLocalizedString("Smallest and most aggressive -- can visibly drift a generation's composition on some prompts.", comment: "")
        case .gptqMixed: return NSLocalizedString("Attention at 8-bit, feed-forward at 4-bit -- best size/stability balance, validated against uniform 4-bit.", comment: "")
        case .klein4b: return NSLocalizedString("Also edits images -- one from the chat or one you attach. Edits take a few minutes.", comment: "")
        }
    }

    /// HF repo this checkpoint is published under -- already in mflux's
    /// native MLX format (mflux is a line-by-line diffusers port), so
    /// downloadModel() just fetches it as-is.
    var hfRepo: String {
        switch self {
        case .gptq8bit: return "roman220220/z-image-turbo-gptq-mlx-8bit"
        case .gptq4bit: return "roman220220/z-image-turbo-gptq-mlx-4bit"
        case .gptqMixed: return "roman220220/z-image-turbo-gptq-mlx-mixed"
        case .klein4b: return "roman220220/flux2-klein-4b-mlx-mixed"
        }
    }

    /// Where the checkpoint lives once downloaded.
    /// Where the checkpoint is: the models folder (`<root>/<repo>`), or
    /// the app's old folder for one downloaded before (MediaModels).
    var localDir: String { MediaModels.path(MediaModels.entry(self)) }

    /// The models the Settings pickers offer: all are published.
    static var selectable: [ImageGenModel] { allCases }

    var isDownloaded: Bool { MediaModels.isInstalled(MediaModels.entry(self)) }

    var mfluxModelName: String { self == .klein4b ? "flux2-klein-4b" : "z-image-turbo" }
    var stepCount: String { self == .klein4b ? "4" : "9" }
    /// Can take an image to change (edit_image).
    var supportsEditing: Bool { self == .klein4b }
}

/// Scales whatever width/height the model's own tool call requested (see
/// ChatClient.executeToolCalls) -- Z-Image-Turbo defaults to 1024x1024,
/// so .balanced is a 1x no-op and .fast/.high bias the canvas down/up from
/// there while preserving the model's own requested aspect ratio.
enum ImageQuality: String, CaseIterable, Identifiable, Codable {
    case fast
    case balanced
    case high

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fast: return NSLocalizedString("Fast (smaller canvas)", comment: "")
        case .balanced: return NSLocalizedString("Balanced (default)", comment: "")
        case .high: return NSLocalizedString("High quality (larger canvas)", comment: "")
        }
    }

    var scale: Double {
        switch self {
        case .fast: return 0.5
        case .balanced: return 1.0
        case .high: return 1.5
        }
    }
}

/// Bootstraps and drives `mflux` (github.com/filipstrand/mflux), an
/// MLX-native local image-generation runtime, for the `generate_image`
/// tool exposed to chat models (see ChatClient.swift). Lives in its own
/// venv, separate from mlx_server_venv -- mflux pulls in its own
/// tokenizer/model-loading stack that has no reason to share a venv (and
/// thus a dependency-resolution outcome) with the chat server.
@MainActor
final class MfluxManager: ObservableObject {
    enum MfluxError: LocalizedError {
        case noPython
        case processFailed(String)
        case outputMissing

        var errorDescription: String? {
            switch self {
            case .noPython:
                return NSLocalizedString("No Python 3.10+ found. Install one from python.org or via Homebrew (https://brew.sh).", comment: "")
            case .processFailed(let detail):
                return String(format: NSLocalizedString("Image generation failed: %@", comment: ""), detail)
            case .outputMissing:
                return NSLocalizedString("Image generation finished but produced no output file.", comment: "")
            }
        }
    }

    @Published private(set) var isBusy: Bool = false

    /// A generation running -- not a download: what another chat's image or
    /// song waits for (both take most of the memory).
    @Published private(set) var isGenerating = false
    @Published private(set) var statusText: String = ""
    // Streamed by the runner during generate() (a decoded preview per
    // denoising step, in memory). nil when not generating.
    @Published private(set) var stepProgress: (step: Int, total: Int)?
    @Published private(set) var previewImage: NSImage?

    /// Pinned: runtime/llmtray_mflux_runner.py drives mflux's internals
    /// (in-memory model, step callbacks), which move between releases -- a
    /// new mflux must not silently break image generation for new installs.
    /// (Never vendor this venv into a DMG: opencv-python in it bundles GPL
    /// codecs; the user's own pip installs it. The App Store build bundles
    /// the same version without opencv-python and torch, which it imports
    /// only where used since 0.21.0: runtime/mflux_runtime.json, adr/0018
    /// §4. Keep the two versions equal.)
    static let mfluxVersion = "0.21.0"
    static var mfluxRequirement: String { "mflux==\(mfluxVersion)" }
    /// Pillow 13's PIL._typing imports numbers._IntegralLike, which exists
    /// only on Python 3.15; mflux 0.21.0 imports PIL._typing, so with Pillow
    /// 13 on 3.14 image generation fails to start. runtime/mflux_runtime.json
    /// pins the same for the App Store build. Lift with a newer mflux.
    static let pillowRequirement = "pillow<13"
    static let pillowMajorLimit = 13

    #if APP_STORE
    private var venvPython: String { BundledRuntime.python }
    #else
    private var venvDir: String { RuntimePaths.externalRuntimeDir + "/mflux_venv" }
    private var venvPython: String { venvDir + "/bin/python3" }
    private var saveBinary: String { venvDir + "/bin/mflux-save" }
    #endif

    /// Where a model's published HF checkpoint is downloaded to -- already
    /// GPTQ-quantized and in mflux's native MLX format, so this is used
    /// as-is with no further on-device processing.
    private func savedModelDir(for model: ImageGenModel) -> String {
        model.localDir
    }

    /// Installs the mflux *package* -- not the model weights, which mflux
    /// downloads itself, lazily, the first time a given model is actually
    /// loaded. Idempotent and cheap once the venv exists.
    private func ensurePackageInstalled() async throws {
        #if APP_STORE
        // Inside the bundle, installed with it: nothing to install.
        #else
        // Cleared however it ends (done, failed, cancelled).
        defer { statusText = "" }
        try FileManager.default.createDirectory(
            atPath: RuntimePaths.externalRuntimeDir, withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: venvDir) {
            // The Full build's own Python first: a clean Mac has no other.
            guard let python = await PythonLocator.findModern(preferring: [MLXRuntimeInstaller.externalFrameworkPython()].compactMap { $0 })
            else { throw MfluxError.noPython }
            statusText = NSLocalizedString("Setting up image generation (first time only)…", comment: "")
            try await runProcess(python, ["-m", "venv", venvDir])
            try await runProcess(venvPython, ["-m", "pip", "install", "--quiet", "--upgrade", "pip"])
        }
        // Also when an install from before the pin has another version.
        if !FileManager.default.fileExists(atPath: saveBinary) || !isAtPin {
            let installing = NSLocalizedString("Installing mflux…", comment: "")
            statusText = installing
            do {
                // Minutes on a first run: which package it's on, not a bare "Installing…".
                try await PipProgress.install(venvPython, [Self.mfluxRequirement, Self.pillowRequirement, "huggingface_hub"]) { [weak self] detail in
                    self?.statusText = installing + " " + detail
                }
            } catch let failure as ProcessRunner.Failure {
                throw MfluxError.processFailed(failure.outputTail)
            }
        }
        #endif
    }

    /// Set up for this model: the venv and the checkpoint in place -- what
    /// generate() will otherwise refuse. An mflux older than the pin is
    /// still set up: generate() brings it to the pin first.
    func isReady(_ model: ImageGenModel) -> Bool {
        FileManager.default.fileExists(atPath: venvPython) && model.isDownloaded
    }

    /// Set up, but mflux isn't at the pin: generate() updates it first.
    var needsUpdate: Bool {
        FileManager.default.fileExists(atPath: venvPython) && !isAtPin
    }

    /// mflux at the pin, and a Pillow it runs with (one from before the
    /// Pillow pin may be 13).
    private var isAtPin: Bool {
        guard installedMfluxVersion() == Self.mfluxVersion else { return false }
        guard let pillow = installedVersion(of: "pillow"), let major = Int(pillow.prefix { $0.isNumber }) else { return true }
        return major < Self.pillowMajorLimit
    }

    /// The mflux version in the venv, from its dist-info folder's name
    /// (mflux-0.21.0.dist-info) -- no Python started for it.
    private func installedMfluxVersion() -> String? { installedVersion(of: "mflux") }

    /// A package's version in the venv, from its dist-info folder's name;
    /// the name in any case (Pillow-10.0.0 or pillow-12.3.0).
    private func installedVersion(of package: String) -> String? {
        #if APP_STORE
        let site = URL(fileURLWithPath: BundledRuntime.packages)
        #else
        guard let site = PythonPackageLicenses.sitePackages(venv: URL(fileURLWithPath: venvDir)) else { return nil }
        #endif
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: site.path) else { return nil }
        let prefix = package.lowercased() + "-"
        return items.first { $0.lowercased().hasPrefix(prefix) && $0.hasSuffix(".dist-info") }
            .map { String($0.dropFirst(prefix.count).dropLast(".dist-info".count)) }
    }

    /// Explicit, user-initiated warm-up: installs mflux if needed, then
    /// downloads the given model's published GPTQ checkpoint from HF ONCE,
    /// caching it under externalRuntimeDir/mflux_models -- every later
    /// generate() call loads straight from that copy. Unlike the old
    /// mflux-native `--quantize` path, there is no on-device quantization
    /// step at all here: these repos are already GPTQ-corrected and saved
    /// in mflux's native MLX format (see MfluxManager's ImageGenModel
    /// docstring), so downloading IS the full preparation step. Called
    /// from a confirmation flow in Settings (see ContentView) before
    /// flipping the feature on, not automatically.
    func downloadModel(_ model: ImageGenModel) async throws {
        guard !isBusy else {
            throw MfluxError.processFailed(NSLocalizedString("The image generator is busy -- try again once it's done.", comment: ""))
        }
        isBusy = true
        defer { isBusy = false }
        guard !model.isDownloaded else { return try await ensurePackageInstalled() }
        // Listed in the menu bar while it runs, the runtime's setup included
        // (MediaDownloads).
        try await MediaDownloads.shared.track(name: model.displayName, entries: [MediaModels.entry(model)],
                                              total: FeatureSetup.downloadBytes(model)) {
            try await ensurePackageInstalled()
            if model.isDownloaded { return }
            try await fetchModel(model)
        }
    }

    /// downloadModel's download itself, into the models folder.
    private func fetchModel(_ model: ImageGenModel) async throws {
        try MediaModels.checkModelsFolder()

        statusText = String(format: NSLocalizedString("Downloading %@…", comment: ""), model.displayName)
        defer { statusText = "" }

        // Into the models folder, under its repo.
        let target = MediaModels.downloadPath(MediaModels.entry(model))
        try FileManager.default.createDirectory(
            atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        // Write to a temp path and rename into place atomically -- a
        // crash/quit partway through the download must not leave a
        // half-written directory that a later fileExists() check above
        // would wrongly treat as "already done."
        let tempDir = target + ".partial-\(UUID().uuidString)"
        do {
            if let handle = await ModelSource.kaggleCopy(of: model.hfRepo) {
                // Our Kaggle mirror (adr/0032); a cancel stops it too.
                try await KaggleFetch.download(handle, into: tempDir)
            } else {
                do {
                    try await runProcess(venvPython, [
                        "-c",
                        """
                        from huggingface_hub import snapshot_download
                        snapshot_download("\(model.hfRepo)", local_dir="\(tempDir)")
                        """,
                    ], cancellable: true)   // Cancel in the download queue: the temp folder goes
                } catch {
                    throw await ModelSource.explain(error, repo: model.hfRepo)
                }
            }
            try MediaModels.clearIncompleteTarget(MediaModels.entry(model))
            try FileManager.default.moveItem(atPath: tempDir, toPath: target)
            MediaModels.didDownload()
        } catch {
            try? FileManager.default.removeItem(atPath: tempDir)
            throw error
        }
    }

    /// Generates one image and returns its PNG bytes -- entirely in memory:
    /// runtime/llmtray_mflux_runner.py drives mflux's Python API and streams
    /// progress, step previews and the result over stdout, so nothing (not
    /// even a temporary file) touches the disk. Matters for temporary chats,
    /// which must leave no trace. (An mflux older than the pin is updated in
    /// the app's venv first: the runtime, nothing of the chat or its image.)
    /// `images`: the image(s) to edit (a model that supportsEditing).
    func generate(prompt: String, width: Int, height: Int, model: ImageGenModel, images: [Data] = []) async throws -> Data {
        // Set up by the download in Settings; never set up mid-chat (a
        // temporary chat must not cause files to be written -- bringing an
        // existing venv's mflux to the pin, below, writes only the app's
        // own runtime, nothing of the chat).
        guard FileManager.default.fileExists(atPath: venvPython) else {
            throw MfluxError.processFailed(NSLocalizedString("Image generation isn't set up -- enable it again in Settings.", comment: ""))
        }
        guard model.isDownloaded else {
            // The Settings toggle only turns on after downloadModel() has
            // succeeded; fail clearly rather than silently do something else.
            throw MfluxError.processFailed(String(format: NSLocalizedString("%@ isn't downloaded yet -- re-enable image generation in Settings.", comment: ""), model.displayName))
        }
        let savedDir = savedModelDir(for: model)

        // Claimed before any suspension: two chat tabs (or a download) can't
        // both run it -- each run can take most of this Mac's memory -- nor
        // both install into the venv.
        guard !isBusy else {
            throw MfluxError.processFailed(NSLocalizedString("The image generator is busy with another chat -- try again once it's done.", comment: ""))
        }
        isBusy = true
        defer {
            isBusy = false
            isGenerating = false
            statusText = ""
            stepProgress = nil
            previewImage = nil
        }
        // Installed before the pin, or by an older app (a new app moved the
        // pin): brought to the pin now, as the audio runtime is before a run
        // -- its internals may not match the runner's otherwise. Only the
        // package, into the app's own venv; nothing about the chat is
        // written. One that can't be updated (offline) says so.
        if !isAtPin {
            do {
                // In a task of its own: Stop (or another chat) cancels the
                // run, but pip is never cut off halfway through replacing
                // packages -- it finishes, then the run ends.
                try await Task { try await self.ensurePackageInstalled() }.value
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MfluxError.processFailed(String(format: NSLocalizedString("Image generation couldn't be updated to mflux %@: %@", comment: ""),
                                                      Self.mfluxVersion, error.localizedDescription))
            }
            guard isAtPin else {
                throw MfluxError.processFailed(String(format: NSLocalizedString("Image generation couldn't be updated to mflux %@: %@", comment: ""),
                                                      Self.mfluxVersion, NSLocalizedString("the installed version didn't change", comment: "")))
            }
        }
        isGenerating = true
        statusText = NSLocalizedString("Generating image…", comment: "")
        stepProgress = (step: 0, total: Int(model.stepCount) ?? 9)
        previewImage = nil

        // width/height must be multiples of 16 for the model's patch size;
        // round rather than reject an odd model-supplied value.
        let roundedWidth = min(max(256, (width / 16) * 16), 2048)
        let roundedHeight = min(max(256, (height / 16) * 16), 2048)
        // klein's runner takes JSON (the prompt and the images to edit).
        let input: Data
        if model == .klein4b {
            input = try JSONSerialization.data(withJSONObject: [
                "prompt": prompt, "images": images.map { $0.base64EncodedString() },
            ])
        } else {
            input = Data(prompt.utf8)
        }
        let result = ImageResult()
        try await ProcessRunner.runStreaming(venvPython, [
            RuntimePaths.runtimeDir + "/llmtray_mflux_runner.py",
            "--width", String(roundedWidth),
            "--height", String(roundedHeight),
            "--steps", model.stepCount,
            "--model", savedDir,
            "--base-model", model.mfluxModelName,
        ], stdin: input, environment: [
            "PYTHONDONTWRITEBYTECODE": "1",
            // The model is local: no Hub lookups (nor their cache writes,
            // from a temporary chat).
            "HF_HUB_OFFLINE": "1",
            // Ours: a runner left behind by a crash is stopped at the
            // next launch (OrphanScan).
            OrphanScan.imageRunnerMarker: "1",
        ], onLine: { [weak self] line in
            guard let message = MfluxRunnerMessage(line: line) else { return }
            switch message {
            case .image(let data):
                result.set(data)
            case .step(let step, let total):
                Task { @MainActor [weak self] in
                    guard let self, self.isBusy else { return }   // a late line after the run
                    self.stepProgress = (step: step, total: total)
                }
            case .preview(let data):
                Task { @MainActor [weak self] in
                    guard let self, self.isBusy, let image = NSImage(data: data) else { return }
                    self.previewImage = image
                }
            }
        })
        guard let data = result.get() else { throw MfluxError.outputMissing }
        return data
    }

    private func runProcess(_ executable: String, _ arguments: [String], cancellable: Bool = false) async throws {
        do {
            try await ProcessRunner.run(executable, arguments, cancellable: cancellable)
        } catch let failure as ProcessRunner.Failure {
            throw MfluxError.processFailed(failure.outputTail)
        }
    }
}

/// The final image, set from the reader thread, read after the run.
private final class ImageResult: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
    func get() -> Data? { lock.lock(); defer { lock.unlock() }; return data }
}
