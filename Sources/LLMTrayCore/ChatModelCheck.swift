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

    /// <root>/<org>/<name> folders the model browser downloaded in full that
    /// LLMTray can't run (isUnusableDownload), sorted by path.
    public static func unusableDownloads(root: String, skip: [String], skipPaths: [String] = [],
                                         fileManager fm: FileManager = .default) -> [String] {
        guard let orgs = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var found: [String] = []
        for org in orgs where !org.hasPrefix(".") {
            let orgPath = root + "/" + org
            guard isRealFolder(orgPath, fm), let names = try? fm.contentsOfDirectory(atPath: orgPath) else { continue }
            for name in names {
                let path = orgPath + "/" + name
                if isUnusableDownload(path, root: root, skip: skip, skipPaths: skipPaths, fileManager: fm) { found.append(path) }
            }
        }
        return found.sorted()
    }

    /// `path`, a <root>/<org>/<name> folder (no links on the way), is one
    /// the model browser downloaded in full (its completion marker) that
    /// holds no config.json: nothing LLMTray can run. Not when it's a repo
    /// another part of the app owns -- `skip` ("org/name", matched as
    /// MediaModelLocation.isOneOf does: image, music and voice models) or
    /// `skipPaths` (where those really are, links resolved). Checked again
    /// right before a removal: the folder may have changed since it was
    /// listed.
    public static func isUnusableDownload(_ path: String, root: String, skip: [String], skipPaths: [String] = [],
                                          fileManager fm: FileManager = .default) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let name = url.lastPathComponent
        let org = url.deletingLastPathComponent()
        guard !name.hasPrefix("."), !org.lastPathComponent.hasPrefix("."), !MediaModelLocation.isPartial(name),
              org.deletingLastPathComponent().path == URL(fileURLWithPath: root).standardizedFileURL.path,
              isRealFolder(org.path, fm), isRealFolder(url.path, fm),
              // The marker the browser writes: a file, not a link or folder.
              type(url.path + "/" + ModelFolder.completionMarkerName, fm) == .typeRegular,
              // No config.json at all -- not a link to a disk that isn't
              // there, nor one an I/O error hides: only "no such file".
              isMissing(url.path + "/config.json"),
              !MediaModelLocation.isOneOf(skip, path: url.path, root: root) else { return false }
        // Nor a folder an installed media model is, or is inside of.
        return !skipPaths.contains { overlaps(url.path, $0) }
    }

    /// Either path, links resolved, is the other or inside it.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = URL(fileURLWithPath: a).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let y = URL(fileURLWithPath: b).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let n = min(x.count, y.count)
        return Array(x.prefix(n)) == Array(y.prefix(n))
    }

    /// Nothing at `path`, not even a dangling link: lstat says ENOENT.
    private static func isMissing(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    /// The item's own type (a link is a link), nil when nothing is there.
    private static func type(_ path: String, _ fm: FileManager) -> FileAttributeType? {
        (try? fm.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    /// A folder, not a link to one (ModelRemoval refuses those too).
    private static func isRealFolder(_ path: String, _ fm: FileManager) -> Bool {
        type(path, fm) == .typeDirectory
    }
}
