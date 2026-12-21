import XCTest
@testable import LLMTrayCore

final class DraftersTests: XCTestCase {
    func testMatchedByShape() {
        // Ornith 1.5 35B-A3B (our MLX build's config, trimmed).
        let ornith: [String: Any] = ["model_type": "qwen3_5_moe", "text_config": [
            "hidden_size": 2048, "num_hidden_layers": 40, "num_experts": 256]]
        XCTAssertEqual(Drafters.repo(forConfig: ornith), Drafters.ornithDFlash)
        XCTAssertEqual(Drafters.runtimeType(Drafters.ornithDFlash), "dflash")
        let gemma: [String: Any] = ["model_type": "gemma4", "text_config": [
            "hidden_size": 2816, "num_hidden_layers": 30, "enable_moe_block": true]]
        XCTAssertEqual(Drafters.repo(forConfig: gemma), Drafters.gemma426B)
        XCTAssertEqual(Drafters.runtimeType(Drafters.gemma426B), "gemma4_assistant")
        // Same family, another size: no drafter.
        let small: [String: Any] = ["model_type": "qwen3_5_moe", "text_config": [
            "hidden_size": 2048, "num_hidden_layers": 48, "num_experts": 256]]
        XCTAssertNil(Drafters.repo(forConfig: small))
        XCTAssertNil(Drafters.repo(forConfig: ["model_type": "qwen4_moe"]))
        XCTAssertGreaterThan(Drafters.bytes(Drafters.ornithDFlash), Drafters.bytes(Drafters.gemma426B))
    }

    func testGlimmer15MatchesAndOneDoesNot() {
        // Muse Glimmer 1.5 and 1.0 have the same text shape; 1.5's vision
        // tower says use_ij_pos_encoding (our builds' configs, trimmed).
        let text: [String: Any] = ["hidden_size": 6656, "num_hidden_layers": 52]
        let v15: [String: Any] = ["model_type": "muse_glimmer", "text_config": text, "vision_config": ["use_ij_pos_encoding": true]]
        XCTAssertEqual(Drafters.repo(forConfig: v15), Drafters.glimmer15DFlash)
        XCTAssertEqual(Drafters.runtimeType(Drafters.glimmer15DFlash), "dflash")
        XCTAssertEqual(Drafters.runtimeMarker(Drafters.glimmer15DFlash)?.file, "models/cache.py")
        XCTAssertNil(Drafters.runtimeMarker(Drafters.ornithDFlash))
        let v10: [String: Any] = ["model_type": "muse_glimmer", "text_config": text, "vision_config": ["hidden_size": 1536]]
        XCTAssertNil(Drafters.repo(forConfig: v10))
        XCTAssertGreaterThan(Drafters.bytes(Drafters.glimmer15DFlash), Drafters.bytes(Drafters.ornithDFlash))
    }

    func testOurGlimmerBuildsMatch() throws {
        let root = NSHomeDirectory() + "/.lmstudio/models/roman220220/"
        func config(_ name: String) -> [String: Any]? {
            FileManager.default.contents(atPath: root + name + "/config.json")
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard let v15 = config("Muse-Glimmer-1.5-30B-qad-mlx-jang") else { throw XCTSkip("not installed") }
        XCTAssertEqual(Drafters.repo(forConfig: v15), Drafters.glimmer15DFlash)
        if let v10 = config("Muse-Glimmer-30B-VL-gptq-mlx-jang") { XCTAssertNil(Drafters.repo(forConfig: v10)) }
    }

    func testOurOrnithBuildMatches() throws {
        // The real config.json, when the model is installed here.
        let path = NSHomeDirectory() + "/.lmstudio/models/roman220220/Ornith-1.5-35B-A3B-gptq-mlx-jang-small/config.json"
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw XCTSkip("not installed") }
        XCTAssertEqual(Drafters.repo(forConfig: obj), Drafters.ornithDFlash)
    }
}
