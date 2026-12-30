import XCTest
@testable import OldMansBookClub

@MainActor
final class LandingTests: XCTestCase {
    func testAMessageJustAboveTheScreenHasNotLanded() {
        let landing = Landing()
        XCTAssertFalse(landing.isOnScreen, "not drawn yet")
        landing.top = -161   // where the scroll stopped on CI, with a photo below it
        XCTAssertFalse(landing.isOnScreen)
        landing.top = 110
        XCTAssertTrue(landing.isOnScreen)
        landing.top = 2000
        XCTAssertFalse(landing.isOnScreen)
    }
}
