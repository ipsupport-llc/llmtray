import Foundation

/// A temporary chat's own tools: what its wrench menu chose, for that chat
/// only (the profile stays as it is). Kept in memory with the chat and gone
/// with it, like everything else in a temporary chat.
public struct TemporaryChatTools: Equatable, Sendable {
    /// No tools at all: nothing is declared to the model, and a call it
    /// makes anyway is refused.
    public var off: Bool
    /// The chat tools on (ToolCatalog names); nil: the profile's.
    public var enabled: Set<String>?

    public init(off: Bool = false, enabled: Set<String>? = nil) {
        self.off = off
        self.enabled = enabled
    }

    /// As a new temporary chat starts: without tools when Settings says so.
    public static func start(withoutTools: Bool) -> TemporaryChatTools {
        TemporaryChatTools(off: withoutTools)
    }

    /// The tools on in this chat, its profile's being `profile`.
    public func enabledTools(profile: Set<String>) -> Set<String> {
        enabled ?? profile
    }

    /// `tool` turned on or off in this chat, from what's on now.
    public func setting(_ tool: String, on: Bool, profile: Set<String>) -> TemporaryChatTools {
        var tools = enabledTools(profile: profile)
        if on { tools.insert(tool) } else { tools.remove(tool) }
        return TemporaryChatTools(off: off, enabled: tools)
    }
}
