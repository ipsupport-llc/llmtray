import XCTest
@testable import LLMTrayCore

final class RuntimeChangesTests: XCTestCase {
    func testMergedPullRequestTitlesNewestFirst() {
        // GitHub's compare lists commits oldest first.
        let messages = [
            "Muse Glimmer 1.5: ij vision positions\n\nDetails.",
            "Merge pull request #77 from ipsupport-llc/glimmer-images\n\nMuse Glimmer: image inputs in the server",
            "Format with the repo's pre-commit hooks",
            "Merge pull request #78 from ipsupport-llc/glimmer-15\n\nMuse Glimmer 1.5: ij vision positions, DFlash on sliding-window targets",
            "Merge pull request #79 from ipsupport-llc/x",
        ]
        XCTAssertEqual(RuntimeChanges.titles(fromCommitMessages: messages), [
            "Muse Glimmer 1.5: ij vision positions, DFlash on sliding-window targets",
            "Muse Glimmer: image inputs in the server",
        ])
    }
}
