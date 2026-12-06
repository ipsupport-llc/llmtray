import Foundation

/// How hard a thinking model thinks (the composer's picker, adr/0022):
/// Off, Low, Medium, High -- High as long as the model takes, as before.
public enum ThinkingEffort: String, CaseIterable, Sendable {
    case off, low, medium, high

    public var title: String {
        switch self {
        case .off: return NSLocalizedString("Off", comment: "thinking effort: none")
        case .low: return NSLocalizedString("Low", comment: "thinking effort")
        case .medium: return NSLocalizedString("Medium", comment: "thinking effort")
        case .high: return NSLocalizedString("High", comment: "thinking effort: as long as the model takes")
        }
    }
}

/// What a model's chat template offers for it.
public enum ThinkingStyle: Equatable, Sendable {
    /// Doesn't think, or nothing to steer: no picker.
    case none
    /// Thinks in a reasoning block (Qwen 3.5, Gemma 4, Nemotron, LFM2.5
    /// Thinking): Off by the template's enable_thinking, Low and Medium by
    /// the server's thinking budget.
    case budget
    /// Has its own effort levels (reasoning_effort: gpt-oss, Inkling 2,
    /// Qwen4), named as its template names them.
    case levels(EffortLevels)
}

/// The names a template's reasoning_effort takes for the picker's levels.
public struct EffortLevels: Equatable, Sendable {
    /// Off's effort name ("off", "none"); nil when the template has none.
    public var off: String?
    /// No off name but the template reads enable_thinking (Qwen3.8): Off
    /// is enable_thinking false. Neither (gpt-oss): Off sends Low.
    public var offBySwitch: Bool
    public var low: String
    public var medium: String
    public var high: String

    /// gpt-oss, and a template whose names aren't found.
    public static let standard = EffortLevels(off: nil, offBySwitch: false, low: "low", medium: "medium", high: "high")

    public init(off: String?, offBySwitch: Bool, low: String, medium: String, high: String) {
        (self.off, self.offBySwitch, self.low, self.medium, self.high) = (off, offBySwitch, low, medium, high)
    }

    static let order = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// From the names a template accepts; only those are sent. nil when
    /// none of them is an effort level.
    public init?(names: [String], readsEnableThinking: Bool) {
        let has = Set(names)
        let levels = Self.order.filter(has.contains)
        guard let first = levels.first, let last = levels.last else { return nil }
        off = has.contains("off") ? "off" : has.contains("none") ? "none" : nil
        offBySwitch = off == nil && readsEnableThinking
        low = has.contains("low") ? "low" : first
        if has.contains("medium") {
            // Inkling 2: medium, high. Qwen3.8: medium, xhigh (no high).
            medium = "medium"
            high = has.contains("high") ? "high" : has.contains("xhigh") ? "xhigh" : last
        } else {
            // Qwen4: low, high (its default), xhigh.
            medium = has.contains("high") ? "high" : levels[levels.count / 2]
            high = has.contains("xhigh") ? "xhigh" : last
        }
    }

    public func name(_ effort: ThinkingEffort) -> String {
        switch effort {
        case .off: return off ?? low
        case .low: return low
        case .medium: return medium
        case .high: return high
        }
    }
}

public enum Thinking {
    /// Reasoning tokens at most for Low and Medium.
    public static let budgets: [ThinkingEffort: Int] = [.low: 512, .medium: 2048]

    /// The budget a user message is sent with, told to the model too (the
    /// server's cut-off mid-thought is the backstop, not the plan): Low and
    /// Medium of a budget model; nil otherwise.
    public static func budgetToTell(style: ThinkingStyle, effort: ThinkingEffort) -> Int? {
        style == .budget ? budgets[effort] : nil
    }

    /// The line put before the user's message for that budget.
    public static func note(budget: Int) -> String {
        "[App note, not the user's words: the user chose a short reasoning effort -- think at most about \(budget) tokens, "
            + "then answer. Your thinking is cut off there.]"
    }

    /// From the model's chat template (its text): levels where it reads
    /// reasoning_effort, a budget where it thinks in a block.
    public static func style(chatTemplate: String?) -> ThinkingStyle {
        guard let t = chatTemplate, !t.isEmpty else { return .none }
        if t.contains("reasoning_effort") {
            let levels = EffortLevels(names: effortNames(inTemplate: t), readsEnableThinking: t.contains("enable_thinking"))
            return .levels(levels ?? .standard)
        }
        for marker in ["enable_thinking", "<think>", "<|channel>", "<|think"] where t.contains(marker) { return .budget }
        return .none
    }

    /// The efforts a template accepts: its effort map's keys (Inkling 2:
    /// `set effort_map = {"none": 0.0, ...}`) or the list it checks
    /// reasoning_effort against (Qwen4: `not in ('xhigh', 'high', 'low', 'off')`).
    static func effortNames(inTemplate template: String) -> [String] {
        // Comments don't declare anything.
        let t = template.replacingOccurrences(of: #"\{#[\s\S]*?#\}"#, with: "", options: .regularExpression)
        let patterns = [#"effort\w*\s*=\s*\{([^}]*)\}"#, #"reasoning_effort\s+(?:not\s+)?in\s*[(\[]([^)\]]*)[)\]]"#]
        let ns = t as NSString
        for (i, pattern) in patterns.enumerated() {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) else { continue }
            let body = ns.substring(with: m.range(at: 1))
            let item = i == 0 ? #"["']([a-z]+)["']\s*:"# : #"["']([a-z]+)["']"#
            guard let itemRE = try? NSRegularExpression(pattern: item) else { continue }
            let b = body as NSString
            let names = itemRE.matches(in: body, range: NSRange(location: 0, length: b.length)).map { b.substring(with: $0.range(at: 1)) }
            if !names.isEmpty { return names }
        }
        return []
    }

    /// The request's fields for an effort. Off is the template's switch and,
    /// for a template that thinks regardless, a budget of nothing -- but not
    /// when the request goes on after a tool's result: a template may leave
    /// the thought channel open there (Gemma 4 does), the model opens a
    /// thought anyway, and a budget of 0 closes it at once, so the model
    /// goes on reasoning in the answer. Unclosed, its thought stays in the
    /// reasoning, out of the answer.
    public static func requestFields(style: ThinkingStyle, effort: ThinkingEffort,
                                     afterToolResult: Bool = false) -> [String: Any] {
        switch (style, effort) {
        case (.none, _), (.budget, .high):
            return [:]
        case (.budget, .off):
            var fields: [String: Any] = ["chat_template_kwargs": ["enable_thinking": false]]
            if !afterToolResult { fields["thinking_budget"] = 0 }
            return fields
        case (.budget, let e):
            return budgets[e].map { ["thinking_budget": $0] } ?? [:]
        case (.levels(let names), .off) where names.offBySwitch:
            return ["chat_template_kwargs": ["enable_thinking": false]]
        case (.levels(let names), let e):
            var kwargs: [String: Any] = ["reasoning_effort": names.name(e)]
            // Qwen4 reads enable_thinking too, and an older runtime sends it
            // true unless told: off by both.
            if e == .off, names.off == "off" { kwargs["enable_thinking"] = false }
            return ["chat_template_kwargs": kwargs]
        }
    }
}
