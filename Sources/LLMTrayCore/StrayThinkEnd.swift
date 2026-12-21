import Foundation

/// A thinking block's close in an answer's text. With thinking off the
/// template closes the block itself (`<think></think>`), and some small
/// models (LFM3) still write a short draft and then `</think>` before the
/// answer; the runtime, past the block already, passes it on as text. What
/// comes before it is the draft -- the template drops it from later turns
/// too -- and what follows is the answer.
///
/// Only once per answer, only with thinking off, and only after a short
/// draft (the caller's part): an answer that later mentions the tag keeps it.
public enum StrayThinkEnd {
    public static let tag = "</think>"
    /// A longer "draft" is an answer, not this quirk.
    public static let maxDraftCharacters = 1000

    /// The draft and the answer when `delta`, arriving after `sofar`, closes
    /// a stray block; nil otherwise.
    public static func split(sofar: String, delta: String) -> (draft: String, answer: String)? {
        guard let close = delta.range(of: tag) else { return nil }
        let draft = sofar + delta[..<close.lowerBound]
        // Not inside a code block (an odd number of fences): that's an example.
        guard draft.count <= maxDraftCharacters, !draft.contains("<think>"),
              draft.components(separatedBy: "```").count % 2 == 1 else { return nil }
        // The quirk's draft is a finished reply ("Hello! How can I help?");
        // text running into the tag ("The closing tag is </think>", "`</think>`")
        // is an answer about it.
        // Closing emphasis, quotes and brackets don't count ("**Hello!**").
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        let bare = String(trimmed.reversed().drop(while: { "*_\"'»”’)]".contains($0) }).reversed())
        // A line break alone isn't an end: "Close it with:\n</think>" is an answer.
        guard trimmed.isEmpty || bare.trimmingCharacters(in: .whitespacesAndNewlines).last.map({ ".!?…。！？".contains($0) }) == true else { return nil }
        return (draft.trimmingCharacters(in: .whitespacesAndNewlines),
                String(delta[close.upperBound...].drop(while: { $0.isWhitespace })))
    }
}
