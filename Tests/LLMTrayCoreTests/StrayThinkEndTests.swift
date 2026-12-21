import XCTest
@testable import LLMTrayCore

final class StrayThinkEndTests: XCTestCase {
    func testDraftAndAnswer() throws {
        // LFM3 1.7B with thinking off (seen live).
        let split = try XCTUnwrap(StrayThinkEnd.split("Привет! Чем могу помочь?</think>Привет! 👋 Чем могу помочь?"))
        XCTAssertEqual(split.draft, "Привет! Чем могу помочь?")
        XCTAssertEqual(split.answer, "Привет! 👋 Чем могу помочь?")
    }

    func testNothingToSplit() {
        XCTAssertNil(StrayThinkEnd.split("Plain answer."))
        // Text about the tags themselves.
        XCTAssertNil(StrayThinkEnd.split("Models wrap thinking in <think> and </think>."))
    }

    func testStreamingCloseFirstThenAnswer() throws {
        // The close arrives before any of the answer.
        let split = try XCTUnwrap(StrayThinkEnd.split("draft\n</think>\n"))
        XCTAssertEqual(split.draft, "draft")
        XCTAssertEqual(split.answer, "")
    }
}
