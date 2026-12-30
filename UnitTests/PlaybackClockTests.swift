import Combine
import XCTest
@testable import OldMansBookClub

/// #9 — while one voice message plays, the ones that aren't must not be redrawn as it ticks. A view is
/// redrawn when an object it watches says it will change, so that's what these count.
@MainActor
final class PlaybackClockTests: XCTestCase {
    private var watching: Set<AnyCancellable> = []

    func testTheClockTickingDoesNotDisturbWhateverWatchesThePlayer() {
        var service = 0, clock = 0
        let player = AudioPlayerService.shared
        player.objectWillChange.sink { service += 1 }.store(in: &watching)
        player.clock.objectWillChange.sink { clock += 1 }.store(in: &watching)

        for tick in 1...30 { player.clock.set(progress: Double(tick) / 100, currentSeconds: tick / 10) }

        XCTAssertEqual(service, 0, "every voice message on screen watches this one")
        XCTAssertEqual(clock, 30 + 3, "each step of the bar, and each new second")
        player.clock.set(progress: 0, currentSeconds: 0)
    }

    func testTheSameTimeAgainSaysNothing() {
        let clock = PlaybackClock()
        clock.set(progress: 0.5, currentSeconds: 4)
        var changes = 0
        clock.objectWillChange.sink { changes += 1 }.store(in: &watching)
        for _ in 0..<10 { clock.set(progress: 0.5, currentSeconds: 4) }
        XCTAssertEqual(changes, 0)
    }

    /// CarPlay moves its own progress display from this: once a second is what it needs.
    func testEachNewSecondIsPublishedOnce() {
        let clock = PlaybackClock()
        var seconds: [Int] = []
        clock.$currentSeconds.dropFirst().sink { seconds.append($0) }.store(in: &watching)
        for tick in 0..<35 { clock.set(progress: Double(tick) / 100, currentSeconds: tick / 10) }
        XCTAssertEqual(seconds, [1, 2, 3])
    }

    func testTheTimeIsShownAsMinutesAndSeconds() {
        XCTAssertEqual([0, 9, 75, 600].map(VoiceScrubber.format), ["0:00", "0:09", "1:15", "10:00"])
    }
}
