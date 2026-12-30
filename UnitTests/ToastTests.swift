import XCTest
@testable import OldMansBookClub

final class ToastTests: XCTestCase {
    func testALongerMessageStaysUpLonger() {
        let short = Toast(text: "Saved to Photos", systemImage: "").seconds
        let long = Toast(text: "Couldn't play this voice message. Check your connection and try again.", systemImage: "").seconds
        XCTAssertEqual(short, 2.55, accuracy: 0.01)
        XCTAssertEqual(long, 5.35, accuracy: 0.01)
    }
}
