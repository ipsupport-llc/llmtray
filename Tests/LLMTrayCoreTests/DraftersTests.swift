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

    func testOurOrnithBuildMatches() throws {
        // The real config.json, when the model is installed here.
        let path = NSHomeDirectory() + "/.lmstudio/models/roman220220/Ornith-1.5-35B-A3B-gptq-mlx-jang-small/config.json"
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw XCTSkip("not installed") }
        XCTAssertEqual(Drafters.repo(forConfig: obj), Drafters.ornithDFlash)
    }
}
