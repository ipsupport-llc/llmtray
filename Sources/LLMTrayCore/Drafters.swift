import Foundation

/// The speculative-decoding drafters we publish, and which model each one
/// speeds up: matched by the model's architecture shape in config.json, so
/// any MLX build of the same base model gets it.
public enum Drafters {
    /// Gemma 4 26B-A4B's MTP drafter (mlx-lm `gemma4_assistant`).
    public static let gemma426B = "roman220220/gemma-4-26B-A4B-it-assistant-mlx-8bit"
    /// Ornith 1.5 35B-A3B's DFlash 2 block drafter (mlx-lm `dflash`):
    /// proposes up to 15 tokens per pass from the model's hidden states.
    public static let ornithDFlash = "roman220220/Ornith-1.5-35B-A3B-DFlash2-mlx"
    /// Muse Glimmer 1.5 30B's DFlash 2 block drafter (Meta's, repacked for
    /// mlx-lm `dflash`); its sliding-window layers need a runtime that rolls
    /// a wrapped window back.
    public static let glimmer15DFlash = "roman220220/Muse-Glimmer-1.5-30B-DFlash2-mlx"

    /// Each drafter's repo and the model family it speeds up.
    public static let families: [String: String] = [
        gemma426B: "Gemma 4 26B-A4B",
        ornithDFlash: "Ornith 1.5 35B-A3B",
        glimmer15DFlash: "Muse Glimmer 1.5 30B",
    ]

    /// The mlx-lm model module a drafter needs in the installed runtime.
    public static func runtimeType(_ repo: String) -> String {
        repo == gemma426B ? "gemma4_assistant" : "dflash"
    }

    /// What else a drafter needs of the installed runtime beyond its model
    /// type: a source file of mlx_lm and a line in it. Glimmer's drafter
    /// needs DFlash to roll back a wrapped sliding window (fork #78); an
    /// older runtime refuses the model.
    public static func runtimeMarker(_ repo: String) -> (file: String, contains: String)? {
        repo == glimmer15DFlash ? ("models/cache.py", "def can_rollback_cache(") : nil
    }

    /// A drafter folder holds a DFlash block drafter (its config has a
    /// `dflash_config`), which drafts only over an unquantized KV cache.
    public static func isBlockDrafter(folder: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: folder + "/config.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["dflash_config"] != nil
    }

    /// About what a drafter takes on disk and in memory.
    public static func bytes(_ repo: String) -> Int64 {
        switch repo {
        case ornithDFlash: return 1_052_513_488
        case glimmer15DFlash: return 1_790_352_080
        default: return 500 * 1_048_576
        }
    }

    /// The drafter for a model with this config.json, or nil.
    public static func repo(forConfig obj: [String: Any]) -> String? {
        let modelType = obj["model_type"] as? String
        let text = (obj["text_config"] as? [String: Any]) ?? obj
        // Ornith 1.5 35B-A3B (and its Qwen 3.5 base): 2048 hidden, 40
        // layers, 256 experts.
        if modelType == "qwen3_5_moe", text["hidden_size"] as? Int == 2048,
           text["num_hidden_layers"] as? Int == 40, text["num_experts"] as? Int == 256 {
            return ornithDFlash
        }
        // Muse Glimmer 1.5 30B: 6656 hidden, 52 layers -- as 1.0, whose
        // weights the drafter doesn't fit; 1.5's vision tower reads its
        // positions row-major (use_ij_pos_encoding), 1.0's doesn't.
        // (A text-only export has no vision tower to tell it by: none.)
        if modelType == "muse_glimmer",
           text["hidden_size"] as? Int == 6656, text["num_hidden_layers"] as? Int == 52,
           (obj["vision_config"] as? [String: Any])?["use_ij_pos_encoding"] as? Bool == true {
            return glimmer15DFlash
        }
        // Gemma 4 26B-A4B: 2816 hidden, 30 layers, MoE block.
        if modelType == "gemma4" || modelType == "gemma4_text",
           text["hidden_size"] as? Int == 2816, text["num_hidden_layers"] as? Int == 30,
           text["enable_moe_block"] as? Bool == true {
            return gemma426B
        }
        return nil
    }
}
