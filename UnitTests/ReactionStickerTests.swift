import XCTest
@testable import OldMansBookClub

/// #264 — the sticker lives in the same field as an emoji, on a server that doesn't know about it.
final class ReactionStickerTests: XCTestCase {
    func testTheServerAcceptsItAsAReaction() {
        // SetReaction refuses more than 16 UTF-16 units, and trims what it's given.
        XCTAssertLessThanOrEqual(ReactionSticker.iMeanGuy.utf16.count, 16)
        XCTAssertEqual(ReactionSticker.iMeanGuy, ReactionSticker.iMeanGuy.trimmingCharacters(in: .whitespaces))
    }

    func testTheStoredWordsNeverChange() {
        // Messages already carry them: a different text would turn those stickers back into words.
        XCTAssertEqual(ReactionSticker.iMeanGuy, "I mean guy!")
    }

    func testEmojiAreNotStickers() {
        for emoji in ["👍", "❤️", "👍🏿", ""] { XCTAssertFalse(ReactionSticker.isSticker(emoji), emoji) }
        XCTAssertTrue(ReactionSticker.isSticker("I mean guy!"))
    }

    // MARK: where it goes

    func testAnEmojiStaysOnTheCorner() {
        XCTAssertEqual(ReactionPlacement.spot(reactions: 45, bubble: 200, onLeft: false), CGPoint(x: 161, y: -12))
        XCTAssertEqual(ReactionPlacement.spot(reactions: 45, bubble: 200, onLeft: true), CGPoint(x: -6, y: -12))
        XCTAssertEqual(ReactionPlacement.spot(reactions: 45, bubble: 40, onLeft: false).y, -12, "on a short message too")
    }

    func testTheStickerHangsOffAShortMessageInsteadOfCoveringTheName() {
        // "OK" is about 42 wide. The name starts at the bubble's own edge, on the same side.
        let received = ReactionPlacement.spot(reactions: 100, bubble: 42, onLeft: false)
        XCTAssertGreaterThan(received.x, 0)
        XCTAssertLessThan(received.x, 42, "still touching the bubble")
        let mine = ReactionPlacement.spot(reactions: 100, bubble: 42, onLeft: true)
        XCTAssertLessThan(mine.x + 100, 42)
        XCTAssertGreaterThan(mine.x + 100, 0, "still touching the bubble")
    }

    func testTheStickerSitsOnTheCornerOfALongerMessage() {
        let spot = ReactionPlacement.spot(reactions: 100, bubble: 240, onLeft: false)
        XCTAssertEqual(spot.x + 100, 246)
        XCTAssertLessThan(spot.y, -12, "higher, clear of the words")
    }

    func testItIsTalliedLikeAnEmoji() {
        var message = Fixture.message()
        message.reactions = [MessageReaction(userId: UUID(), emoji: "I mean guy!"), MessageReaction(userId: UUID(), emoji: "👍"),
                             MessageReaction(userId: UUID(), emoji: "I mean guy!")]
        XCTAssertEqual(message.reactionTallies.map(\.emoji), ["I mean guy!", "👍"])
        XCTAssertEqual(message.reactionTallies.map(\.count), [2, 1])
    }
}
