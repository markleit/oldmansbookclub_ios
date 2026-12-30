import XCTest
@testable import OldMansBookClub

/// #299, #301 — the record a freeze leaves is the only clue to its cause, and it's written while the
/// app is about to be killed. These freeze the main thread for real and check what's on disk.
final class FreezeWatchTests: XCTestCase {
    private var file: URL!
    private var watch: FreezeWatch?

    /// What the watcher sent, from whichever thread it did.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [FreezeRecord] = []
        var fail = false
        func add(_ r: FreezeRecord) throws {
            lock.lock(); defer { lock.unlock() }
            if fail { throw URLError(.notConnectedToInternet) }
            records.append(r)
        }
        var all: [FreezeRecord] { lock.lock(); defer { lock.unlock() }; return records }
    }
    private let sent = Sent()

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("freeze-\(UUID().uuidString)/freeze.json")
    }

    override func tearDown() {
        watch?.stop()
        watch = nil
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    private func makeWatch(loopModes: [CFRunLoopMode] = [.commonModes]) -> FreezeWatch {
        let sent = sent
        let made = FreezeWatch(file: file, interval: 0.1, threshold: 0.4, loopModes: loopModes) { try sent.add($0) }
        watch = made
        return made
    }

    private func saved() -> FreezeRecord? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(FreezeRecord.self, from: $0) }
    }

    private func save(_ record: FreezeRecord) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file)
    }

    private func freeze(seconds: Int, recovered: Bool) -> FreezeRecord {
        FreezeRecord(screen: "Profile", startedAt: Fixture.epoch, seconds: seconds, recovered: recovered,
                     redraws: ["ProfileView ×900"], passes: 450, layouts: ["bar 44.0", "bar 96.0"],
                     trail: "+0s launch → +90s tab Profile", appVersion: "2.4")
    }

    // MARK: a real freeze

    @MainActor
    func testAFrozenMainThreadIsOnDiskWhileItIsStillFrozen() throws {
        makeWatch().start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // healthy first
        XCTAssertNil(saved())

        Breadcrumbs.record("tab Profile")
        Redraws.note("ProfileView")   // before the freeze: must not be blamed for it
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        for _ in 0..<7 { Redraws.note("Looping"); Thread.sleep(forTimeInterval: 0.15) }   // main blocked ~1 s

        // Read before the main thread gets a chance to answer: this is all a killed app leaves.
        let record = try XCTUnwrap(saved(), "nothing was written during the freeze")
        XCTAssertEqual(record.screen, "Profile")
        XCTAssertFalse(record.recovered)
        XCTAssertEqual(record.passes, 0, "the main loop wasn't turning")
        XCTAssertEqual(record.redraws.first?.hasPrefix("Looping ×"), true, "\(record.redraws)")
        XCTAssertFalse(record.redraws.contains { $0.hasPrefix("ProfileView") }, "\(record.redraws)")
        XCTAssertEqual(record.trail?.contains("tab Profile"), true)
        XCTAssertTrue(record.isWorthReporting)
        Breadcrumbs.record("tab Library")
    }

    /// The kind in the crash logs: the main loop keeps turning but never reaches its queue.
    @MainActor
    func testALoopThatNeverEndsRecordsItsPassesAndLayout() throws {
        // The main queue isn't served in a mode of our own, so nothing else gets a turn there — but
        // the loop goes round, and the watcher's observer with it.
        let mode = CFRunLoopMode("freeze-test" as CFString)
        makeWatch(loopModes: [.commonModes, mode]).start()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let end = Date().addingTimeInterval(1.2)
        while Date() < end {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), mode.rawValue, {})
            CFRunLoopRunInMode(mode, 0.002, true)
        }

        let record = try XCTUnwrap(saved(), "nothing was written during the freeze")
        XCTAssertGreaterThan(record.passes, 10)
        XCTAssertFalse(record.layouts.isEmpty, "no layout recorded")
        XCTAssertTrue(record.layouts.allSatisfy { $0.contains("safe") || $0 == "no window" }, "\(record.layouts)")
    }

    @MainActor
    func testAnAppThatIsJustBusyLeavesNothing() {
        makeWatch().start()
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.15)   // stutters, each under the threshold
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNil(saved())
    }

    // MARK: telling a freeze from a suspended app

    func testTheDetectorReportsAFreezeThenItsEnd() {
        var detector = FreezeDetector(threshold: 3, suspendedGap: 2.5)
        var asked = 0
        XCTAssertEqual(detector.tick(now: 0, answered: false) { asked += 1 }, .none)
        XCTAssertEqual(detector.tick(now: 1, answered: true) { asked += 1 }, .none)
        XCTAssertEqual(detector.tick(now: 2, answered: false) { asked += 1 }, .none)
        XCTAssertEqual(detector.tick(now: 3, answered: false) { asked += 1 }, .none)
        XCTAssertEqual(detector.tick(now: 4, answered: false) { asked += 1 }, .frozen(for: 3))
        XCTAssertEqual(detector.tick(now: 5, answered: false) { asked += 1 }, .frozen(for: 4))
        XCTAssertEqual(asked, 2, "one question at a time")
        XCTAssertEqual(detector.tick(now: 6, answered: true) { asked += 1 }, .recovered(after: 5))
        XCTAssertEqual(detector.tick(now: 7, answered: true) { asked += 1 }, .none)
    }

    func testAnAppIosSuspendedIsNotFrozen() {
        var detector = FreezeDetector(threshold: 3, suspendedGap: 2.5)
        _ = detector.tick(now: 0, answered: false) {}
        // Suspended before it could answer, and woken two hours later.
        XCTAssertEqual(detector.tick(now: 7200, answered: false) {}, .none)
        XCTAssertEqual(detector.tick(now: 7201, answered: true) {}, .none)
        // Frozen on waking still counts (Dec 28: reopened, then stuck).
        for t in 7202...7203 { XCTAssertEqual(detector.tick(now: TimeInterval(t), answered: false) {}, .none) }
        XCTAssertEqual(detector.tick(now: 7204, answered: false) {}, .frozen(for: 3))
    }

    // MARK: sending

    func testAFreezeThatKilledTheAppIsSentOnTheNextLaunchOnce() async throws {
        try save(freeze(seconds: 4, recovered: false))
        await makeWatch().sendSaved()
        await watch?.sendSaved()
        XCTAssertEqual(sent.all, [freeze(seconds: 4, recovered: false)])
        XCTAssertNil(saved())
    }

    func testItIsKeptUntilItCanBeSent() async throws {
        try save(freeze(seconds: 4, recovered: false))
        sent.fail = true
        await makeWatch().sendSaved()
        XCTAssertNotNil(saved())
        sent.fail = false
        await watch?.sendSaved()
        XCTAssertEqual(sent.all.count, 1)
    }

    func testAShortStallThatPassedIsNotReported() async throws {
        try save(freeze(seconds: 4, recovered: true))
        await makeWatch().sendSaved()
        XCTAssertEqual(sent.all, [])
        XCTAssertNil(saved())
        XCTAssertTrue(freeze(seconds: 5, recovered: true).isWorthReporting)
    }

    func testTheReportSaysWhatWasLooping() {
        let record = freeze(seconds: 9, recovered: false)
        XCTAssertEqual(record.summary, "App froze on Profile for 9s and was closed")
        XCTAssertEqual(record.oneLine, "frozen 9s on Profile, closed | loop passes 450 | redrawn: ProfileView ×900 | "
            + "layout: bar 44.0 / bar 96.0 | trail: +0s launch → +90s tab Profile")
        XCTAssertEqual(FreezeWatch.signature(record), "freezeprofile24")

        var inApple = record
        inApple.redraws = []
        XCTAssertTrue(inApple.oneLine.contains("redrawn: none of our views"))
    }
}
