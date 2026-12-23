import XCTest
@testable import LLMTrayCore

final class DiskRoomTests: XCTestCase {
    func testRefusal() {
        let gb: Int64 = 1 << 30
        XCTAssertNil(DiskRoom.refusal(freeBytes: nil))
        XCTAssertNil(DiskRoom.refusal(freeBytes: 40 * gb))
        XCTAssertNil(DiskRoom.refusal(freeBytes: 5 * gb))
        let message = DiskRoom.refusal(freeBytes: 3 * gb / 2)
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("1.5 GB") ?? false)
        XCTAssertTrue(DiskRoom.refusal(freeBytes: 0)?.contains("0.0 GB") ?? false)
    }

    func testFreeBytesOfThisMac() {
        XCTAssertGreaterThan(DiskRoom.freeBytes() ?? 0, 0)
    }
}
