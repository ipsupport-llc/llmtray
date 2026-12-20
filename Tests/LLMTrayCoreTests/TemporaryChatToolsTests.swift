import XCTest
@testable import LLMTrayCore

final class TemporaryChatToolsTests: XCTestCase {
    func testStartsFromTheProfileUnlessSettingsSaysWithout() {
        let profile: Set<String> = ["web_search", "calculator"]
        let plain = TemporaryChatTools.start(withoutTools: false)
        XCTAssertFalse(plain.off)
        XCTAssertEqual(plain.enabledTools(profile: profile), profile)
        XCTAssertTrue(TemporaryChatTools.start(withoutTools: true).off)
    }

    func testATogglesChangeThisChatOnlyFromWhatIsOnNow() {
        let profile: Set<String> = ["web_search", "calculator"]
        var tools = TemporaryChatTools.start(withoutTools: false)
        tools = tools.setting("web_search", on: false, profile: profile)
        XCTAssertEqual(tools.enabledTools(profile: profile), ["calculator"])
        // The profile changing afterwards doesn't undo this chat's choice.
        XCTAssertEqual(tools.enabledTools(profile: ["web_search", "calculator", "weather"]), ["calculator"])
        tools = tools.setting("weather", on: true, profile: profile)
        XCTAssertEqual(tools.enabledTools(profile: profile), ["calculator", "weather"])
    }

    func testNoToolsKeepsTheChoiceUnderneath() {
        let profile: Set<String> = ["web_search"]
        var tools = TemporaryChatTools().setting("calculator", on: true, profile: profile)
        tools.off = true
        XCTAssertTrue(tools.setting("weather", on: true, profile: profile).off)
        tools.off = false
        XCTAssertEqual(tools.enabledTools(profile: profile), ["web_search", "calculator"])
    }
}
