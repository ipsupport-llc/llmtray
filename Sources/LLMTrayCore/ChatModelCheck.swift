import Foundation

/// Told apart from the chat models mlx-lm loads: the other MLX repos a
/// Hugging Face search turns up -- image generators (mflux, diffusers),
/// speech and sound models. A chat model has a config.json at its top; an
/// mflux or diffusers checkpoint holds its parts (transformer/, vae/,
/// text_encoder/) instead, and the models list never shows it.
public enum ChatModelCheck {
    /// Hub libraries whose repos are never chat models.
    static let otherLibraries: Set<String> = ["mflux", "diffusers"]
    /// Hub pipelines that make pictures, video or sound, or transcribe it.
    static let otherPipelines: Set<String> = [
        "text-to-image", "image-to-image", "unconditional-image-generation",
        "text-to-video", "image-to-video", "video-to-video",
        "text-to-speech", "text-to-audio", "audio-to-audio", "automatic-speech-recognition",
    ]

    /// A search result worth showing as a chat model: its Hub library and
    /// pipeline (either may be missing) aren't one of the above.
    public static func mayBeChatModel(library: String?, pipeline: String?) -> Bool {
        if let library, otherLibraries.contains(library.lowercased()) { return false }
        if let pipeline, otherPipelines.contains(pipeline.lowercased()) { return false }
        return true
    }

    /// A repo's files (paths from its top) include the config.json mlx-lm
    /// loads a model by.
    public static func hasTopConfig(_ paths: [String]) -> Bool {
        paths.contains("config.json")
    }

    /// <root>/<org>/<name> folders the model browser downloaded in full (its
    /// completion marker) that hold no config.json: nothing LLMTray can run,
    /// listed so they can be removed. `skip`: repos ("org/name") another
    /// part of the app owns (image, music and voice models), matched as
    /// MediaModelLocation.isOneOf does. Sorted by path.
    public static func unusableDownloads(root: String, skip: [String], fileManager fm: FileManager = .default) -> [String] {
        guard let orgs = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var found: [String] = []
        for org in orgs where !org.hasPrefix(".") {
            let orgPath = root + "/" + org
            guard isRealFolder(orgPath, fm), let names = try? fm.contentsOfDirectory(atPath: orgPath) else { continue }
            for name in names where !name.hasPrefix(".") && !MediaModelLocation.isPartial(name) {
                let path = orgPath + "/" + name
                guard isRealFolder(path, fm),
                      fm.fileExists(atPath: path + "/" + ModelFolder.completionMarkerName),
                      !fm.fileExists(atPath: path + "/config.json"),
                      !MediaModelLocation.isOneOf(skip, path: path, root: root) else { continue }
                found.append(path)
            }
        }
        return found.sorted()
    }

    /// A folder, not a link to one (ModelRemoval refuses those too).
    private static func isRealFolder(_ path: String, _ fm: FileManager) -> Bool {
        guard let attributes = try? fm.attributesOfItem(atPath: path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeDirectory
    }
}
