import XCTest
@testable import LLMTrayCore

final class StrayThinkEndTests: XCTestCase {
    func testDraftAndAnswer() throws {
        // LFM3 1.7B with thinking off (seen live): the tag is one token.
        let split = try XCTUnwrap(StrayThinkEnd.split(sofar: "Привет! Чем могу помочь?", delta: "</think>"))
        XCTAssertEqual(split.draft, "Привет! Чем могу помочь?")
        XCTAssertEqual(split.answer, "")
        let joined = try XCTUnwrap(StrayThinkEnd.split(sofar: "Hi", delta: "!</think> Hello!"))
        XCTAssertEqual(joined.draft, "Hi!")
        XCTAssertEqual(joined.answer, "Hello!")
        XCTAssertEqual(StrayThinkEnd.split(sofar: "**Hello!**", delta: "</think>Hi!")?.answer, "Hi!")
    }

    func testNothingToSplit() {
        XCTAssertNil(StrayThinkEnd.split(sofar: "Plain", delta: " answer."))
        // Text about the tags themselves.
        XCTAssertNil(StrayThinkEnd.split(sofar: "Models wrap thinking in <think> and ", delta: "</think>"))
        // An answer about the tag runs into it.
        XCTAssertNil(StrayThinkEnd.split(sofar: "The closing tag is ", delta: "</think>"))
        XCTAssertNil(StrayThinkEnd.split(sofar: "Use `", delta: "</think>`."))
        XCTAssertNil(StrayThinkEnd.split(sofar: "Close it with:\n", delta: "</think>"))
        XCTAssertNil(StrayThinkEnd.split(sofar: "Example.\n```\nDone.\n", delta: "</think>\n```"))
        // A long answer that mentions it later is an answer.
        XCTAssertNil(StrayThinkEnd.split(sofar: String(repeating: "word ", count: 300), delta: "</think>"))
    }
}
