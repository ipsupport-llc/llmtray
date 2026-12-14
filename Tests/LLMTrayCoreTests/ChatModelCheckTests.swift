import XCTest
@testable import LLMTrayCore

final class ChatModelCheckTests: XCTestCase {
    func testSearchHidesImageAndSoundModels() {
        // Live Hub answers for FLUX.2 klein 9B conversions.
        XCTAssertFalse(ChatModelCheck.mayBeChatModel(library: "mflux", pipeline: nil))
        XCTAssertFalse(ChatModelCheck.mayBeChatModel(library: "mlx", pipeline: "text-to-image"))
        XCTAssertFalse(ChatModelCheck.mayBeChatModel(library: "diffusers", pipeline: "image-to-image"))
        XCTAssertFalse(ChatModelCheck.mayBeChatModel(library: "mlx", pipeline: "automatic-speech-recognition"))
        XCTAssertTrue(ChatModelCheck.mayBeChatModel(library: "mlx", pipeline: "text-generation"))
        XCTAssertTrue(ChatModelCheck.mayBeChatModel(library: "mlx", pipeline: "image-text-to-text"))
        XCTAssertTrue(ChatModelCheck.mayBeChatModel(library: nil, pipeline: nil))
    }

    func testTopConfigOnly() {
        // mflux-community/flux2-klein-9b-mflux-q4's files.
        XCTAssertFalse(ChatModelCheck.hasTopConfig(["README.md", "text_encoder/model.safetensors.index.json",
                                                     "transformer/0.safetensors", "vae/0.safetensors"]))
        XCTAssertFalse(ChatModelCheck.hasTopConfig(["vae/config.json"]))
        XCTAssertTrue(ChatModelCheck.hasTopConfig(["config.json", "model.safetensors"]))
    }

    func testUnusableDownloadsAreCompleteFoldersWithoutConfig() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("unusable-\(UUID())").path
        addTeardownBlock { try? fm.removeItem(atPath: root) }
        func folder(_ repo: String, config: Bool, marker: Bool) throws {
            let path = root + "/" + repo
            try fm.createDirectory(atPath: path + "/transformer", withIntermediateDirectories: true)
            if config { try Data("{}".utf8).write(to: URL(fileURLWithPath: path + "/config.json")) }
            if marker { try Data().write(to: URL(fileURLWithPath: path + "/" + ModelFolder.completionMarkerName)) }
        }
        try folder("mflux-community/flux2-klein-9b-mflux-q4", config: false, marker: true)
        try folder("mlx-community/chat", config: true, marker: true)
        // Still downloading, or put there by hand / another app: not ours to call unusable.
        try folder("org/half", config: false, marker: false)
        // An image model the app downloads itself.
        try folder("roman220220/Z-Image", config: false, marker: true)
        try folder("org/x.partial", config: false, marker: true)
        try fm.createSymbolicLink(atPath: root + "/linked", withDestinationPath: root + "/mflux-community")

        XCTAssertEqual(ChatModelCheck.unusableDownloads(root: root, skip: ["roman220220/z-image"]),
                       [root + "/mflux-community/flux2-klein-9b-mflux-q4"])
        XCTAssertEqual(ChatModelCheck.unusableDownloads(root: root + "/missing", skip: []), [])
    }
}
