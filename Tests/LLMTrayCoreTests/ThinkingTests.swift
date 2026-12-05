import XCTest
@testable import LLMTrayCore

final class ThinkingTests: XCTestCase {
    func testStyleFromTheTemplate() {
        XCTAssertEqual(Thinking.style(chatTemplate: nil), .none)
        XCTAssertEqual(Thinking.style(chatTemplate: "{{ messages }}"), .none, "Llama, Mistral: nothing to steer")
        XCTAssertEqual(Thinking.style(chatTemplate: "{%- if enable_thinking is false %}<think>\n\n</think>{% endif %}"), .budget, "Qwen 3.5")
        XCTAssertEqual(Thinking.style(chatTemplate: "<|channel>thought"), .budget, "Gemma 4")
        XCTAssertEqual(Thinking.style(chatTemplate: "Reasoning: {{ reasoning_effort }} <think>"), .levels(.standard), "gpt-oss: its own levels first")
    }

    /// Low and Medium are told to the model as well as cut off by the server.
    func testTheBudgetIsTold() {
        XCTAssertEqual(Thinking.budgetToTell(style: .budget, effort: .low), 512)
        XCTAssertEqual(Thinking.budgetToTell(style: .budget, effort: .medium), 2048)
        XCTAssertNil(Thinking.budgetToTell(style: .budget, effort: .high))
        XCTAssertNil(Thinking.budgetToTell(style: .budget, effort: .off), "the template turns it off")
        XCTAssertNil(Thinking.budgetToTell(style: .levels(.standard), effort: .low), "gpt-oss has its own levels")
        XCTAssertNil(Thinking.budgetToTell(style: .none, effort: .low))
        let note = Thinking.note(budget: 512)
        XCTAssertTrue(note.hasPrefix("[App note, not the user's words:") && note.contains("about 512 tokens"), note)
    }

    func testRequestFields() {
        XCTAssertTrue(Thinking.requestFields(style: .none, effort: .low).isEmpty)
        XCTAssertTrue(Thinking.requestFields(style: .budget, effort: .high).isEmpty, "High: as before, no limit")
        let off = Thinking.requestFields(style: .budget, effort: .off)
        XCTAssertEqual((off["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertEqual(off["thinking_budget"] as? Int, 0, "a template that thinks anyway is closed at once")
        let afterTool = Thinking.requestFields(style: .budget, effort: .off, afterToolResult: true)
        XCTAssertEqual((afterTool["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertNil(afterTool["thinking_budget"], "after a tool's result an opened thought stays in the reasoning")
        XCTAssertEqual(Thinking.requestFields(style: .budget, effort: .low, afterToolResult: true)["thinking_budget"] as? Int, 512)
        XCTAssertEqual(Thinking.requestFields(style: .budget, effort: .low)["thinking_budget"] as? Int, 512)
        XCTAssertEqual(Thinking.requestFields(style: .budget, effort: .medium)["thinking_budget"] as? Int, 2048)
        XCTAssertEqual(effort(.standard, .medium), "medium")
        XCTAssertEqual(effort(.standard, .off), "low", "gpt-oss can't turn it off")
        XCTAssertNil(Thinking.requestFields(style: .levels(.standard), effort: .high)["thinking_budget"])
    }

    private func effort(_ names: EffortLevels, _ e: ThinkingEffort) -> String? {
        (Thinking.requestFields(style: .levels(names), effort: e)["chat_template_kwargs"] as? [String: Any])?["reasoning_effort"] as? String
    }

    /// Inkling 2: an effort map with "none".
    func testInklingLevels() {
        let inkling = #"{%- set effort_map = {"none": 0.0, "minimal": 0.1, "low": 0.2, "medium": 0.7, "high": 0.9, "xhigh": 0.99, "max": 0.99} -%}{{ reasoning_effort }}"#
        guard case .levels(let names) = Thinking.style(chatTemplate: inkling) else { return XCTFail("levels") }
        XCTAssertEqual(ThinkingEffort.allCases.map { effort(names, $0) }, ["none", "low", "medium", "high"])
        XCTAssertNil((Thinking.requestFields(style: .levels(names), effort: .off)["chat_template_kwargs"] as? [String: Any])?["enable_thinking"])
        XCTAssertEqual(Thinking.style(chatTemplate: #"{# {"none": 1} #}{% set x = {"none": 0} %}Reasoning: {{ reasoning_effort }}"#), .levels(.standard),
                       "a \"none\" key that isn't an effort level")
    }

    /// Qwen3.8: xhigh, medium and low (no "high"); off by enable_thinking.
    func testQwen38Levels() {
        let qwen38 = "{%- if enable_thinking is undefined or enable_thinking is true %}{%- set resolved_reasoning_effort = reasoning_effort|default('xhigh') %}{%- if resolved_reasoning_effort not in ('xhigh', 'medium', 'low') %}{{ raise_exception('x') }}{%- endif %}{%- endif %}"
        guard case .levels(let names) = Thinking.style(chatTemplate: qwen38) else { return XCTFail("levels") }
        XCTAssertEqual(ThinkingEffort.allCases.dropFirst().map { effort(names, $0) }, ["low", "medium", "xhigh"])
        let off = Thinking.requestFields(style: .levels(names), effort: .off)["chat_template_kwargs"] as? [String: Any]
        XCTAssertEqual(off?["enable_thinking"] as? Bool, false)
        XCTAssertNil(off?["reasoning_effort"])
        // Only names it lists; a list without levels is the standard.
        XCTAssertEqual(EffortLevels(names: ["off", "high", "xhigh"], readsEnableThinking: true)?.low, "high")
        XCTAssertNil(EffortLevels(names: ["off"], readsEnableThinking: false))
        XCTAssertEqual(Thinking.style(chatTemplate: "{# reasoning_effort in ('a', 'b') #}{{ reasoning_effort }}"), .levels(.standard))
    }

    /// Qwen4: xhigh, high, low and off, and "medium" is an error.
    func testQwen4Levels() {
        let qwen4 = "{%- if reasoning_effort is not none and reasoning_effort not in ('xhigh', 'high', 'low', 'off') -%}{{ raise_exception('x') }}{%- endif -%}{%- if enable_thinking -%}{%- endif -%}"
        guard case .levels(let names) = Thinking.style(chatTemplate: qwen4) else { return XCTFail("levels") }
        XCTAssertEqual(ThinkingEffort.allCases.map { effort(names, $0) }, ["off", "low", "high", "xhigh"])
        let off = Thinking.requestFields(style: .levels(names), effort: .off)["chat_template_kwargs"] as? [String: Any]
        XCTAssertEqual(off?["enable_thinking"] as? Bool, false, "the template refuses enable_thinking=true with off")
        XCTAssertNil((Thinking.requestFields(style: .levels(names), effort: .low)["chat_template_kwargs"] as? [String: Any])?["enable_thinking"])
    }
}
