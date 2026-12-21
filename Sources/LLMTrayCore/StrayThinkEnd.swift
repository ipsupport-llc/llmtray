import Foundation

/// A thinking block's close in an answer's text. With thinking off the
/// template closes the block itself (`<think></think>`), and some small
/// models (LFM3) still write a draft and then `</think>` before the answer;
/// the runtime, past the block already, passes it on as text. What comes
/// before it is the draft -- the template drops it from later turns too --
/// and what follows is the answer.
public enum StrayThinkEnd {
    public static let tag = "</think>"

    /// The draft and the answer, or nil when there's no stray close (none,
    /// or one the text also opens: text about the tags themselves).
    public static func split(_ content: String) -> (draft: String, answer: String)? {
        guard let close = content.range(of: tag) else { return nil }
        let before = content[..<close.lowerBound]
        guard !before.contains("<think>") else { return nil }
        let after = content[close.upperBound...]
        return (before.trimmingCharacters(in: .whitespacesAndNewlines),
                String(after.drop(while: { $0.isWhitespace })))
    }
}
