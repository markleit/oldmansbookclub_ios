import XCTest

/// UI tests with no backend at all — the app is pointed at a stub HTTP server that runs as a
/// genuine macOS process (`scripts/hermetic_stub.py`), started by `scripts/start_hermetic_stub.sh`
/// from the UI-test target's pre-build phase and from `scripts/regression.sh`.
///
/// `HermeticTestCase` holds the shared setup and helpers; the tests live in subclasses that CI runs
/// as parallel halves (#204) — `HermeticChatUITests` and `HermeticMediaUITests` below.
///
/// It used to be a Swift `NWListener` created directly inside this test class instead. That
/// version was reachable instantly from ITS OWN process (proven directly, with a raw `URLSession`
/// call from inside the runner) but never reachable from the app under test — a SEPARATE
/// Simulator-hosted process — for the full duration of any test, every time, on a completely
/// fresh device and in CI alike. iOS Simulator does not reliably bridge loopback connections
/// BETWEEN two Simulator-hosted apps, only from a Simulator app to a genuine macOS host process.
/// Running the stub as a real host process puts it on the same footing as the live lane's real
/// API — which never had this problem, for exactly that reason.
///
/// These are the flows whose correctness is entirely client-side once the data exists — what the
/// app DRAWS, not what the server computes. Anything depending on real server behaviour — blob
/// uploads, SignalR delivery, unread arithmetic — belongs in lane B or the API integration suite,
/// and is NOT here.
///
/// If iterating on this file with `xcodebuild test` directly instead of through
/// `scripts/regression.sh`, uninstall the app AND reset the Keychain before every run —
/// `xcrun simctl uninstall <udid> com.markleit.oldmansbookclub.dev && xcrun simctl keychain
/// <udid> reset` (regression.sh's own `reset_simulator_state()` already does both). Keychain
/// survives a plain uninstall, and the stub's dev-login always returns the exact same fixed
/// tokens ("stub-access-token"/"stub-refresh-token") — so a stale Keychain entry from an earlier
/// run looks perpetually valid, `AuthViewModel.init()` sets `isAuthenticated = true` before Dev
/// Login is ever tapped, and `TokenStore.shared.userId` (UserDefaults-only, wiped by a plain
/// uninstall) stays nil for the rest of the session. Confirmed directly this way once: every
/// screen that doesn't read `userId` rendered fine regardless, while `sendMessage()`'s
/// `guard let userId = TokenStore.shared.userId` failed with "Session error" — nothing wrong with
/// the app, purely a gap in ad hoc local iteration.
class HermeticTestCase: XCTestCase {
    var app: XCUIApplication!

    /// Fixed by the pre-action script — see `scripts/hermetic_stub.py`'s `PORT`.
    let stubBaseURL = "http://127.0.0.1:51235"

    override func setUpWithError() throws {
        continueAfterFailure = false
        // The stub is a long-lived process shared by every test in this run (unlike the old
        // per-test Swift object), so each test resets it explicitly for the isolation a fresh
        // object used to give for free.
        try controlRequest(path: "/_stub/reset", method: "POST")
        try setMessages(["First seeded message", "Second seeded message"])
    }

    override func tearDown() {
        // Kill the app NOW, not when the next test launches its own. Otherwise it's still running
        // when the next test resets the stub, and an unfinished send (#204: a backgrounded text, a
        // photo still uploading) gets "sign-in expired", refreshes into the NEXT test's sign-in and
        // lands there — seen on CI as a "refused" message that arrived, and a text-send test
        // receiving the previous test's text.
        app?.terminate()
        app = nil
        super.tearDown()
    }

    /// Launches pointed at the stub. `-debugServerBaseURL` lands in UserDefaults, which is exactly
    /// where ServerEnvironment already looks (#120) — so this needs no production code at all.
    ///
    /// The EULA-skip key MUST match `OldMansBookClubApp.swift`'s actual `@AppStorage` key exactly
    /// (`hasAcceptedEULA_v2`, not `hasAcceptedEULA`) — this was wrong for a long time and was the
    /// real cause of #126's "stub sometimes unreachable" flake (see `openCurrentBook()`'s doc
    /// comment). A launch-argument override that never matches anything the app reads is silently
    /// a no-op, not an error, which is exactly what made it invisible for so long.
    ///
    /// `freshState: false` relaunches WITHOUT wiping local state — what a test of "it was still
    /// queued after the app was killed" needs. `extraArguments` are DEBUG launch overrides, e.g.
    /// the send timings (#204 T2: `-sendWaitingAfter 3`, `-sendTimingScale 0.1`).
    func launch(freshState: Bool = true, extraArguments: [String] = []) {
        app = XCUIApplication()
        app.launchArguments += [
            "-debugServerBaseURL", stubBaseURL,
            "-hasAcceptedEULA_v2", "YES",
            // Start from the stub's data alone — see OldMansBookClubApp.init.
            "-uiTestFreshLocalState", freshState ? "YES" : "NO",
        ] + extraArguments
        app.launch()
        SystemAlerts.dismissAny()

        let devLogin = app.buttons["Dev Login (Debug)"]
        if devLogin.waitForExistence(timeout: 5) { devLogin.tap() }
        // Push registration fires after login, so the notification prompt arrives here.
        SystemAlerts.dismissAny()
    }

    /// Distinguishes "the app never reached the stub" from "the stub answered wrong" — the two
    /// have identical symptoms on screen (an empty library) and completely different causes.
    func assertStubWasReached(_ context: String) throws {
        let requests = try requestedPaths()
        XCTAssertFalse(requests.isEmpty, """
            \(context): the app made NO request to the stub at \(stubBaseURL). It could not \
            reach the host-level stub process, so this is a Simulator/environment problem, not \
            an app one. Confirm the scheme's pre-action started it — check /tmp/ombc-hermetic-stub.log.
            """)
    }

    /// Taps into the current book's chat. Was "known unresolved" (#126) for a long time — eight
    /// causes ruled out one at a time (occlusion, tap mechanism, Book decoding, deep-link
    /// interference, navigation gating, an app crash, a nested gesture, HTTP/1.0 reuse) with the
    /// identical symptom surviving every one of them. The actual cause (found 2026-09-12): this
    /// class's own `launch()` passed the wrong launch-argument key for skipping the EULA screen
    /// (`hasAcceptedEULA` instead of the app's real `hasAcceptedEULA_v2`), so on a freshly
    /// reinstalled app the EULA screen showed instead of the login screen, "Dev Login (Debug)"
    /// never appeared within its 5s wait, the tap was silently skipped, and the app never made
    /// its first request — which looked identical to "reached the library, then can't navigate"
    /// whenever an EARLIER test in the same run had already persisted EULA acceptance in
    /// UserDefaults (a real write that survives relaunches, unlike the broken launch-arg
    /// override), and looked identical to "no request reaches the stub" on a genuinely fresh
    /// install. Confirmed via the app's own console log
    /// (`log stream --predicate 'process == "OldMansBookClub"'`): zero URLSession tasks were ever
    /// created on a failing run. See `launch()`'s fixed launch argument.
    func openCurrentBook() {
        let discussionText = app.staticTexts["Discussion"].firstMatch
        XCTAssertTrue(discussionText.waitForExistence(timeout: 15), "Library never rendered from the stub")

        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Discussion'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Book row button not found")
        row.tap()
        XCTAssertTrue(app.textViews["messageTextField"].waitForExistence(timeout: 10), "Chat never loaded")
    }

    // #173 — iOS-keyboard model: a quick tap sends the emoji (the hold gesture must not eat taps);
    // press-and-hold opens the six tone variants; the chosen tone is remembered for THAT emoji only
    // and shows in the grid and on the quick reaction bar. Grid cells and quick-bar buttons are
    // looked up by identifier because a sent reaction adds a same-emoji pill to the chat behind.
    // Ends by restoring the default tone — the choice persists in UserDefaults across tests.
    /// Waits for an element to GO AWAY. `XCTAssertFalse(x.waitForExistence(...))` is not this: it
    /// returns true the instant the element is still on screen — e.g. a sheet mid-dismiss on a slow
    /// CI runner — so it failed a correct dismissal in CI while passing locally.

    func openPhotoViewer() -> XCUIElement {
        let bubble = app.buttons["photoMessage"].firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10), "photo bubble never rendered")
        bubble.tap()
        let viewer = app.descendants(matching: .any)["fullScreenImage"].firstMatch
        XCTAssertTrue(viewer.waitForExistence(timeout: 10), "full-screen photo never opened")
        XCTAssertTrue(waitForValue(of: viewer, containing: "zoom=1.00"), "viewer didn't lay out at 1×")
        return viewer
    }

    func waitForValue(of element: XCUIElement, containing text: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value CONTAINS %@", text)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    func setSaved(_ saved: [Any]) throws {
        try controlRequest(path: "/_stub/saved", method: "POST", jsonBody: saved)
    }

    func openSavedMessages() {
        let menu = app.buttons["attachmentMenuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let item = app.buttons["Saved Messages"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "+ menu has no Saved Messages")
        item.tap()
        XCTAssertTrue(app.navigationBars["Saved Messages"].waitForExistence(timeout: 10), "Saved Messages never opened")
    }

    /// The viewer's "k of N" as (k, N). The app's chat cache can hold photos from earlier tests
    /// (same stub message ids), so tests reason about movement relative to where they start.
    func counterPosition() -> (Int, Int)? {
        let parts = app.staticTexts["photoCounter"].label.components(separatedBy: " of ")
        guard parts.count == 2, let k = Int(parts[0]), let n = Int(parts[1]) else { return nil }
        return (k, n)
    }

    /// One page step: swipe, then wait for the counter. A synthetic swipe that lands while the
    /// previous page is still settling can be dropped on a loaded machine (seen once locally
    /// while a release build ran), so retry the swipe once — a wrong page still fails.
    func page(_ swipe: () -> Void, to expected: String) -> Bool {
        for _ in 0..<2 {
            swipe()
            if waitForCounter(expected) { return true }
        }
        return false
    }

    func waitForCounter(_ text: String, timeout: TimeInterval = 5) -> Bool {
        let counter = app.staticTexts["photoCounter"]
        let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: counter)
        return XCTWaiter().wait(for: [match], timeout: timeout) == .completed
    }

    func sentMessages() throws -> [[String: Any]] {
        let data = try controlRequest(path: "/_stub/sent", method: "GET")
        return (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    func bookPatches() throws -> [[String: Any]] {
        let data = try controlRequest(path: "/_stub/book-patches", method: "GET")
        return (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    func waitForDisappearance(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }

    /// Each item is a text body, or e.g. `["type": "Photo"]` for a photo the stub serves itself.
    func setMessages(_ messages: [Any]) throws {
        try controlRequest(path: "/_stub/messages", method: "POST", jsonBody: messages)
    }

    func requestedPaths() throws -> [String] {
        let data = try controlRequest(path: "/_stub/requests", method: "GET")
        return (try? JSONSerialization.jsonObject(with: data) as? [String]) ?? []
    }

    @discardableResult
    func controlRequest(path: String, method: String, jsonBody: Any? = nil) throws -> Data {
        var request = URLRequest(url: URL(string: stubBaseURL + path)!)
        request.httpMethod = method
        if let jsonBody {
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        var result: Result<Data, Error>?
        let done = XCTestExpectation(description: path)
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error { result = .failure(error) } else { result = .success(data ?? Data()) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        guard let result else { throw URLError(.timedOut) }
        switch result {
        case .success(let data): return data
        case .failure(let error): throw error
        }
    }
}

/// CI shard 1 (#204 C1): library, chat rendering, a text send, emoji, Saved Messages, speed, Edit Book.
final class HermeticChatUITests: HermeticTestCase {
    // #299 — the app freezes and is killed; the next launch reports where it froze.
    func test299AFreezeThatKillsTheAppIsReportedOnTheNextLaunch() throws {
        launch(extraArguments: ["-uiTestFreezeOn", "Profile"])
        XCTAssertTrue(app.tabBars.buttons["Profile"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Profile"].tap()
        Thread.sleep(forTimeInterval: 12)   // 4 s until it freezes, 3 s to notice; don't touch it meanwhile
        app.terminate()

        launch(freshState: false)
        var reports: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(15)
        while reports.isEmpty, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            let data = try controlRequest(path: "/_stub/diagnostics", method: "GET")
            reports = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        }
        XCTAssertEqual(reports.count, 1, "the freeze wasn't reported")
        let summary = reports.first?["summary"] as? String ?? ""
        XCTAssertTrue(summary.hasPrefix("App froze on Profile for") && summary.hasSuffix("and was closed"), summary)
        XCTAssertEqual(reports.first?["kind"] as? String, "hang")
    }

    func testTheLibraryRendersBothStatusGroups() throws {
        launch()

        // Two books, one current and one future — the shape the reorder screen and the library
        // sections both depend on. Against a live database this assertion depends on whatever
        // state that database happens to be in.
        let rendered = app.staticTexts["Seed: Current Read"].waitForExistence(timeout: 15)
        if !rendered { try assertStubWasReached("library never rendered") }
        XCTAssertTrue(rendered, "the stub answered but the library did not render its books")
        XCTAssertTrue(app.staticTexts["Seed: Future Read"].exists)
    }

    // #204 PR 6 (H15, O6) — a message held up by an outage arrives with an older tap time: it's
    // placed there, out of sight of someone reading at the bottom, so the chat says so. #275: it's
    // unread (it arrived after the reader's marker), which is what puts it on the pill.
    func testH15ALateArrivalGoesAtItsTapTimeWithANewMessageAboveChip() throws {
        func seconds(_ s: Int) -> String { String(format: "2026-09-01T12:%02d:%02d.000Z", s / 60, s % 60) }
        let earlier: [[String: Any]] = (0..<30).map { ["body": "message \($0)", "sent_at": seconds($0 * 10)] }
        try setMessages(earlier)
        launch()
        openCurrentBook()   // opening marks these read
        XCTAssertTrue(app.staticTexts["message 29"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Tapped between messages 2 and 3, received an hour later.
        let late: [String: Any] = ["body": "held up by an outage", "sent_at": seconds(25),
                                   "received_at": "2026-09-01T13:30:00.000Z"]
        try setMessages(earlier + [late])
        openCurrentBook()

        let chip = app.buttons["newMessageAboveChip"]
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "no '↑ New message above' for a late arrival out of sight")
        let lateBubble = app.staticTexts["held up by an outage"]
        XCTAssertFalse(lateBubble.exists && lateBubble.isHittable, "it's above, out of sight — not at the bottom")
        chip.tap()
        XCTAssertTrue(app.staticTexts["held up by an outage"].waitForExistence(timeout: 5), "the chip didn't jump to it")
        XCTAssertTrue(waitForDisappearance(chip, timeout: 5), "the chip stays once the message is seen")
    }

    // #275 (O6, D2 option b) — away for a while: you land at the newest, and the unread messages
    // above the screen are one tap away, starting with the oldest.
    func testO6ABacklogAboveTheScreenGetsAnUnreadPillThatGoesToTheOldest() throws {
        func seconds(_ s: Int) -> String { String(format: "2026-09-01T12:%02d:%02d.000Z", s / 60, s % 60) }
        try setMessages((0..<30).map { ["body": "message \($0)", "sent_at": seconds($0 * 10)] })
        launch()
        openCurrentBook()
        XCTAssertTrue(app.staticTexts["message 29"].waitForExistence(timeout: 10), "didn't land at the newest")

        let pill = app.buttons["newMessageAboveChip"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "no pill for unread messages above the screen")
        XCTAssertEqual(pill.label, "Unread messages", "the pill shows no count")
        pill.tap()
        let oldest = app.staticTexts["message 0"]
        XCTAssertTrue(oldest.waitForExistence(timeout: 5) && oldest.isHittable, "the pill didn't go to the oldest unread")
        XCTAssertTrue(waitForDisappearance(pill, timeout: 5), "the pill stays once nothing unread is above")
    }

    // The pill used to stop short of the message when tall ones (photos) sat just below it: the chat
    // guesses the height of messages it hasn't drawn. The pill then went away with nothing to show.
    func testTheUnreadPillLandsOnTheMessageAboveTallPhotos() throws {
        func at(_ s: Int) -> String { String(format: "2026-09-01T12:%02d:%02d.000Z", s / 60, s % 60) }
        let old: [[String: Any]] = [["type": "Voice", "sent_at": at(0)]] + (1..<5).map { ["type": "Photo", "sent_at": at($0)] }
        try setMessages(old + (5..<75).map { ["body": "message \($0)", "sent_at": at($0 * 10)] })
        launch()
        openCurrentBook()
        XCTAssertTrue(app.staticTexts["message 74"].waitForExistence(timeout: 10))
        let pill = app.buttons["newMessageAboveChip"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10))
        pill.tap()
        let play = app.buttons.matching(identifier: "voicePlayButton").firstMatch
        let onScreen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: play)
        XCTAssertEqual(XCTWaiter().wait(for: [onScreen], timeout: 15), .completed, "it stopped short: \(play.exists ? "\(play.frame)" : "not drawn")")
    }

    // #275 (O6) — voice is unread until heard, like the library number: skipped on one visit, it's
    // still pointed at on the next, after opening has marked everything else read.
    func testO6AVoiceMessageSkippedOnAnEarlierVisitStillGetsThePill() throws {
        func seconds(_ s: Int) -> String { String(format: "2026-09-01T12:%02d:%02d.000Z", s / 60, s % 60) }
        let voice: [String: Any] = ["type": "Voice", "sent_at": seconds(0)]
        try setMessages([voice] + (1..<30).map { ["body": "message \($0)", "sent_at": seconds($0 * 10)] })
        launch()
        openCurrentBook()   // first visit: lands at the newest; the voice message is far above, unplayed
        XCTAssertTrue(app.staticTexts["message 29"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        openCurrentBook()   // text is read now; the voice message isn't
        XCTAssertTrue(app.staticTexts["message 29"].waitForExistence(timeout: 10))
        let pill = app.buttons["newMessageAboveChip"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "an unheard voice message above the screen got no pill")
        XCTAssertEqual(pill.label, "Unread messages", "the pill shows no count")
        pill.tap()
        let play = app.buttons.matching(identifier: "voicePlayButton").firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 5) && play.isHittable, "the pill didn't go to the voice message")
        XCTAssertTrue(waitForDisappearance(pill, timeout: 5))
    }

    func testTheChatRendersTheMessagesTheServerReturned() throws {
        launch()
        openCurrentBook()
        XCTAssertTrue(app.staticTexts["First seeded message"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Second seeded message"].exists)
    }

    func testASentMessageAppearsOnceNotTwice() throws {
        launch()
        openCurrentBook()
        let body = "hermetic send \(Int(Date().timeIntervalSince1970))"
        let field = app.textViews["messageTextField"]
        field.tap()
        field.typeText(body)
        let sendButton = app.buttons["sendButton"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5), "sendButton never appeared after typing")
        sendButton.tap()
        XCTAssertTrue(app.staticTexts[body].waitForExistence(timeout: 10), "the sent message never appeared")
        // Polling, not a single synchronous count — BookDetailView's ForEach keys on Message.id,
        // and SendReconciler.replaceOptimistic swaps the array element's id (the local clientId)
        // for the server's new UUID at the same index, so SwiftUI's diffing can legitimately show
        // both views for one transition frame. A real #35 regression looks different: the count
        // STAYS at 2 because a second MESSAGE was appended, not because a view is still finishing
        // an animation.
        let bubbles = app.staticTexts.matching(identifier: body)
        let deadline = Date().addingTimeInterval(3)
        while bubbles.count > 1 && Date() < deadline { usleep(100_000) }
        XCTAssertEqual(bubbles.count, 1, "the optimistic bubble and its confirmation both rendered and neither went away")
    }

    func testTheEmojiPickerRendersItsGridAndSwitchesCategory() throws {
        launch()
        openCurrentBook()
        let message = app.staticTexts["First seeded message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.press(forDuration: 0.6)
        let plus = app.buttons["addEmojiReactionButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 5), "Reaction bar's + button never appeared")
        plus.tap()
        XCTAssertTrue(app.buttons["🥰"].waitForExistence(timeout: 10), "Emoji grid never rendered")
        app.buttons["🍔"].firstMatch.tap()
        XCTAssertTrue(app.buttons["🍕"].waitForExistence(timeout: 5), "switching category did not change the grid")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(waitForDisappearance(app.buttons["🍕"]), "the picker never dismissed")
    }

    // #264 — "I mean guy!": on from the hold menu, off the same way, sent as its words.
    func test264TheIMeanGuyStickerGoesOnAMessageAndComesOffAgain() throws {
        launch()
        openCurrentBook()
        let message = app.staticTexts["First seeded message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        let onMessage = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'I mean guy!' AND identifier != 'quickReaction.sticker'")).firstMatch
        XCTAssertFalse(onMessage.exists)

        func tapSticker() {
            message.press(forDuration: 0.6)
            let sticker = app.buttons["quickReaction.sticker"]
            XCTAssertTrue(sticker.waitForExistence(timeout: 5), "the hold menu has no sticker")
            XCTAssertTrue(sticker.isHittable)
            sticker.tap()
        }
        tapSticker()
        XCTAssertTrue(onMessage.waitForExistence(timeout: 5), "the sticker isn't on the message")
        tapSticker()
        XCTAssertTrue(waitForDisappearance(onMessage), "a second tap didn't take it off")

        let sent = try requestedPaths().filter { $0.hasSuffix("/reactions") }.map { $0.prefix { $0 != " " } }
        XCTAssertEqual(sent, ["POST", "DELETE"])
    }

    func testSkinTonesArePressAndHoldAndRememberedPerEmoji() throws {
        launch()
        openCurrentBook()
        let message = app.staticTexts["First seeded message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))

        func openPeopleGrid() {
            message.press(forDuration: 0.6)
            let plus = app.buttons["addEmojiReactionButton"]
            XCTAssertTrue(plus.waitForExistence(timeout: 5), "Reaction bar's + button never appeared")
            plus.tap()
            XCTAssertTrue(app.buttons["🥰"].waitForExistence(timeout: 10), "Emoji grid never rendered")
            app.buttons["👋"].firstMatch.tap()   // People tab
            XCTAssertTrue(app.buttons["emoji.👍"].waitForExistence(timeout: 5), "People grid never rendered")
        }
        let cancel = app.buttons["Cancel"].firstMatch

        // A quick tap on a tone-able emoji still sends it and closes the picker.
        openPeopleGrid()
        app.buttons["emoji.👋"].tap()
        XCTAssertTrue(waitForDisappearance(cancel), "a quick tap on a tone-able emoji did not pick it")

        // Hold → variants → pick dark.
        openPeopleGrid()
        XCTAssertEqual(app.buttons["emoji.👍"].label, "👍")
        app.buttons["emoji.👍"].press(forDuration: 0.8)
        let dark = app.buttons["skinTone.5"]
        XCTAssertTrue(dark.waitForExistence(timeout: 5), "press-and-hold did not open the tone variants")
        dark.tap()
        XCTAssertTrue(waitForDisappearance(cancel), "choosing a tone did not pick the emoji")

        // Remembered for 👍 only: quick bar and grid show it; ✋ is untouched.
        message.press(forDuration: 0.6)
        let quickThumb = app.buttons["quickReaction.👍"]
        XCTAssertTrue(quickThumb.waitForExistence(timeout: 5))
        XCTAssertEqual(quickThumb.label, "👍🏿", "the quick bar's 👍 did not follow the tone chosen for it")
        XCTAssertEqual(app.buttons["quickReaction.❤️"].label, "❤️")
        app.buttons["addEmojiReactionButton"].tap()
        XCTAssertTrue(app.buttons["🥰"].waitForExistence(timeout: 10))
        app.buttons["👋"].firstMatch.tap()
        XCTAssertTrue(app.buttons["emoji.👍"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["emoji.👍"].label, "👍🏿", "the grid did not show 👍 in its remembered tone")
        XCTAssertEqual(app.buttons["emoji.✋"].label, "✋", "a tone chosen for 👍 leaked onto ✋")

        // A hold on an emoji without tones does nothing special — no variants appear.
        app.buttons["😀"].firstMatch.tap()   // Smileys tab
        app.buttons["emoji.😂"].press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["skinTone.5"].waitForExistence(timeout: 2), "a non-tone emoji offered tones")

        // Restore the default for 👍.
        if cancel.exists { app.buttons["👋"].firstMatch.tap() } else { openPeopleGrid() }
        app.buttons["emoji.👍"].press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["skinTone.0"].waitForExistence(timeout: 5))
        app.buttons["skinTone.0"].tap()
    }

    /// The bug (#192): tapping a saved message forwarded it into the current chat and closed the
    /// sheet. Now it opens the photo, and Saved Messages is still there afterwards.
    func testTappingASavedPhotoOpensItInsteadOfForwarding() throws {
        try setSaved([["type": "Photo"]])
        launch()
        openCurrentBook()
        openSavedMessages()

        let open = app.buttons["savedOpen"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 10), "saved photo row never rendered")
        open.tap()
        let viewer = app.descendants(matching: .any)["fullScreenImage"].firstMatch
        XCTAssertTrue(viewer.waitForExistence(timeout: 10), "tapping a saved photo didn't open it")
        app.buttons["viewerClose"].tap()
        XCTAssertTrue(waitForDisappearance(viewer))
        XCTAssertTrue(app.navigationBars["Saved Messages"].exists, "Saved Messages closed — the tap forwarded instead of opening")
    }

    func testTappingSavedTextShowsItInFull() throws {
        let long = "A saved thought that is long enough to be cut off in the list row, so the detail screen has to show all of it — every last word."
        try setSaved([long])
        launch()
        openCurrentBook()
        openSavedMessages()

        let row = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'A saved thought'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.navigationBars["Saved Message"].waitForExistence(timeout: 5), "text detail never opened")
        XCTAssertTrue(app.staticTexts[long].exists, "detail doesn't show the full text")
        XCTAssertTrue(app.buttons["Copy"].exists)
    }

    /// Forward is separate: ↗ → pick any chat (this one pinned first) → confirm. The stub has no
    /// SignalR hub, so the send itself fails here — which also proves a failure is reported in
    /// Saved Messages instead of silently closing it. (A real forward is covered on device.)
    func testForwardAsksWhichChatThenConfirms() throws {
        try setSaved(["Forward me"])
        launch()
        openCurrentBook()
        openSavedMessages()

        let forward = app.buttons["savedForward"].firstMatch
        XCTAssertTrue(forward.waitForExistence(timeout: 10), "no Forward button on the saved row")
        forward.tap()
        XCTAssertTrue(app.navigationBars["Forward to…"].waitForExistence(timeout: 5), "chat picker never opened")
        XCTAssertTrue(app.buttons["forwardTo-Seed: Current Read"].waitForExistence(timeout: 10), "current chat not offered")
        let other = app.buttons["forwardTo-Seed: Future Read"]
        XCTAssertTrue(other.waitForExistence(timeout: 10), "other chats in the club not offered")

        other.tap()
        XCTAssertTrue(app.staticTexts["Forward to Seed: Future Read?"].waitForExistence(timeout: 5), "no confirmation before forwarding")
        let confirm = app.buttons["Forward"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Forwarded to Seed: Future Read"].waitForExistence(timeout: 5), "no confirmation it's on its way")
        XCTAssertTrue(app.navigationBars["Saved Messages"].exists, "forwarding should leave you in Saved Messages")

        // H16 (#204 PR 9): sent like any message — the send endpoint, the saved message's id, and a
        // client id so a retry is never a second copy. (It was a one-shot SignalR call.)
        var sent: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(15)
        while sent.isEmpty, Date() < deadline {
            sent = try sentMessages()
            if sent.isEmpty { Thread.sleep(forTimeInterval: 0.2) }
        }
        let forwarded = try XCTUnwrap(sent.first, "the forward never reached the server")
        XCTAssertNotNil(forwarded["forward_message_id"] as? String)
        XCTAssertNotNil(forwarded["client_id"] as? String)
        XCTAssertEqual(forwarded["body"] as? String, "Forward me", "the forwarded copy takes the saved message's content")
    }

    /// The slider stays; + / − step 0.05× at a time (2.2; was 0.25×) and stop at the ends. Driven
    /// from Saved Messages, whose voice row shows the speed control without playing: the chat
    /// bubble's only appears DURING playback, and a CI simulator may stop playback (no audio
    /// device) and close the popover mid-test. Same VerticalSpeedSlider either way.
    func testSpeedButtonsStepFiveHundredthsAndStopAtTheEnds() throws {
        try setSaved([["type": "Voice"]])
        launch()
        openCurrentBook()
        openSavedMessages()

        let bunny = app.buttons["Playback speed"].firstMatch
        XCTAssertTrue(bunny.waitForExistence(timeout: 10), "saved voice row has no speed control")
        bunny.tap()

        let value = app.staticTexts["speedValue"]
        let up = app.buttons["speedUp"], down = app.buttons["speedDown"]
        XCTAssertTrue(value.waitForExistence(timeout: 5), "speed popover never opened")

        // 1× to 4× is 60 taps now, so reach each end with the slider: drag from the middle of the
        // track (between the value and −) past its end, onto the + or − button, which clamps.
        func slide(toTop: Bool) {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = value.frame.midX
            let start = origin.withOffset(CGVector(dx: x, dy: (value.frame.maxY + down.frame.minY) / 2))
            let end = origin.withOffset(CGVector(dx: x, dy: toTop ? up.frame.midY : down.frame.midY))
            start.press(forDuration: 0.2, thenDragTo: end)
        }

        // Start from a known place (the persisted rate may be anything).
        slide(toTop: false)
        XCTAssertEqual(value.label, "1×")
        XCTAssertFalse(down.isEnabled, "− should be disabled at 1×")

        up.tap()
        XCTAssertEqual(value.label, "1.05×")
        up.tap()
        XCTAssertEqual(value.label, "1.1×")
        down.tap()
        XCTAssertEqual(value.label, "1.05×")

        slide(toTop: true)
        XCTAssertEqual(value.label, "4×")
        XCTAssertFalse(up.isEnabled, "+ should be disabled at 4×")
        down.tap()
        XCTAssertEqual(value.label, "3.95×")
        XCTAssertTrue(up.isEnabled, "+ should come back below 4×")

        // Leave the persisted rate at 1× for whatever runs next.
        slide(toTop: false)
        XCTAssertEqual(value.label, "1×")
    }

    /// A club admin picks a photo as the book's cover: it previews on the Edit screen, and Save
    /// uploads it (club media) and sends its URL with the edit — and only then.
    func testEditBookChangesTheCoverToAChosenPhoto() throws {
        launch()
        openCurrentBook()

        let menu = app.buttons["bookMenuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let edit = app.buttons["Edit Book"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "book menu has no Edit Book")
        edit.tap()

        let change = app.buttons["changeCoverMenu"]
        XCTAssertTrue(change.waitForExistence(timeout: 10), "Edit Book has no Change Cover")
        change.tap()
        XCTAssertFalse(app.buttons["Take Photo"].exists, "camera was deliberately left out")
        XCTAssertTrue(app.buttons["Search Google Books"].exists)
        app.buttons["Choose Photo"].tap()

        // Single-selection picker: tapping a photo picks it and closes the picker.
        let thumbs = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'"))
        XCTAssertTrue(thumbs.firstMatch.waitForExistence(timeout: 20), "photo picker never showed the library")
        thumbs.element(boundBy: 0).tap()
        XCTAssertTrue(app.descendants(matching: .any)["chosenCoverImage"].waitForExistence(timeout: 15),
                      "the chosen photo didn't preview as the cover")
        XCTAssertTrue(try bookPatches().isEmpty, "nothing should be sent before Save")

        app.buttons["saveBookButton"].tap()

        var patches: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            patches = try bookPatches()
            if !patches.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(patches.count, 1, "Save should send exactly one edit")
        let cover = patches.first?["cover_url"] as? String ?? ""
        XCTAssertTrue(cover.contains("/_stub/media/photo.png?u="),
                      "the edit should carry the uploaded photo's URL, got '\(cover)'")
        XCTAssertEqual(patches.first?["title"] as? String, "Seed: Current Read", "title must be untouched")
    }

    /// Editing only the title must not send a cover at all — the server keeps the existing one.
    func testEditBookWithoutTouchingTheCoverSendsNoCover() throws {
        launch()
        openCurrentBook()
        app.buttons["bookMenuButton"].tap()
        app.buttons["Edit Book"].tap()

        let titleField = app.textFields["bookTitleField"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 10))
        titleField.tap()
        titleField.typeText(" 2")
        app.buttons["saveBookButton"].tap()

        var patches: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            patches = try bookPatches()
            if !patches.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(patches.count, 1)
        XCTAssertNil(patches.first?["cover_url"], "an untouched cover must be left out of the edit")
    }

    /// #211 — when the book search can't be done (Google Books down: our API answers 503), Add Book
    /// says so instead of looking exactly like "no such book"; the next search that does answer
    /// (the stub's normal one: no matches) takes the message away again.
    func testAddBookSaysSoWhenBookSearchIsUnavailable() throws {
        try controlRequest(path: "/_stub/script", method: "POST",
                           jsonBody: ["route": "GET /books/search", "responses": [["status": 503]]])
        launch()
        let menu = app.buttons["libraryMenuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 15), "Library never rendered from the stub")
        menu.tap()
        let add = app.buttons["Add Book"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), "library menu has no Add Book")
        add.tap()

        let titleField = app.textFields["bookTitleField"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 10), "Add Book sheet never appeared")
        titleField.tap()
        titleField.typeText("Dune")
        let unavailable = app.staticTexts["bookSearchUnavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 10),
                      "a failed search showed nothing: \((try? requestedPaths()) ?? [])")

        titleField.typeText(" Messiah")
        let answered = Date().addingTimeInterval(10)
        while try requestedPaths().filter({ $0.hasPrefix("GET /books/search") }).count < 2, Date() < answered {
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(unavailable.waitForNonExistence(timeout: 10),
                      "the message stayed after a search that worked")
    }

    /// #211 — the same for Edit Book → Change Cover → Search Google Books.
    func testEditBookCoverSearchSaysSoWhenBookSearchIsUnavailable() throws {
        try controlRequest(path: "/_stub/script", method: "POST",
                           jsonBody: ["route": "GET /books/search", "responses": [["status": 503]]])
        launch()
        openCurrentBook()
        let menu = app.buttons["bookMenuButton"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let edit = app.buttons["Edit Book"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "book menu has no Edit Book")
        edit.tap()
        let change = app.buttons["changeCoverMenu"]
        XCTAssertTrue(change.waitForExistence(timeout: 10), "Edit Book has no Change Cover")
        change.tap()
        app.buttons["Search Google Books"].tap()

        let message = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'available right now'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10), "a failed cover search showed nothing")
        XCTAssertFalse(app.staticTexts["No Google Books covers found for this title."].exists)
    }
}

/// CI shard 2 (#204 C1): the photo viewer, Save to Photos, sharing, swiping, multi-photo sends.
final class HermeticMediaUITests: HermeticTestCase {
    // MARK: - #300: media links that expired in the saved chat

    /// A long chat with a photo and an unheard voice message at the very top, below the newest page.
    /// Opened once while links are handed out already expired, so the phone's saved chat holds dead
    /// links for both — and no saved copy of either file. Then relaunched with links working again.
    private func reopenAChatWhoseOldLinksExpired(linksWorkAgain: Bool) throws {
        func seconds(_ s: Int) -> String { String(format: "2026-09-01T12:%02d:%02d.000Z", s / 60, s % 60) }
        let old: [[String: Any]] = [["type": "Voice", "sent_at": seconds(0)], ["type": "Photo", "sent_at": seconds(1)]]
        try setMessages(old + (2..<70).map { ["body": "message \($0)", "sent_at": seconds($0 * 10)] })
        try setLinkLifetime(0)
        launch()
        openCurrentBook()
        goToTheOldVoiceMessage()   // pages it in, so it's saved
        app.terminate()

        if linksWorkAgain { try setLinkLifetime(3600) }
        launch(freshState: false)
        openCurrentBook()
        goToTheOldVoiceMessage()
    }

    private func goToTheOldVoiceMessage() {
        XCTAssertTrue(app.staticTexts["message 69"].waitForExistence(timeout: 10))
        let pill = app.buttons["newMessageAboveChip"]
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "no pill for the unheard voice message")
        pill.tap()
        let play = app.buttons.matching(identifier: "voicePlayButton").firstMatch
        // It exists as soon as its page loads, while the chat is still scrolling to it.
        let onScreen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: play)
        XCTAssertEqual(XCTWaiter().wait(for: [onScreen], timeout: 30), .completed, "the old voice message isn't on screen")
    }

    private func setLinkLifetime(_ seconds: Int) throws {
        try controlRequest(path: "/_stub/link-lifetime", method: "POST", jsonBody: ["seconds": seconds])
    }

    private func mediaStatuses(_ file: String) throws -> [Int] {
        let data = try controlRequest(path: "/_stub/media-requests", method: "GET")
        let all = (try JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        return all.filter { $0["file"] as? String == file }.compactMap { $0["status"] as? Int }
    }

    private func waitForMedia(_ file: String, timeout: TimeInterval = 15) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try mediaStatuses(file).contains(200) { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    func test300AnOldVoiceMessageAndPhotoStillLoadAfterTheirSavedLinksExpired() throws {
        try reopenAChatWhoseOldLinksExpired(linksWorkAgain: true)

        XCTAssertTrue(try waitForMedia("m1/photo.png"), "the old photo never loaded")
        app.buttons.matching(identifier: "voicePlayButton").firstMatch.tap()
        XCTAssertTrue(try waitForMedia("m0/voice.m4a"), "the old voice message never loaded")
        XCTAssertFalse(app.staticTexts[Self.playbackFailure].exists)
    }

    private static let playbackFailure = "Couldn't play this voice message. Check your connection and try again."

    func test300AVoiceMessageThatCannotBePlayedSaysSo() throws {
        try reopenAChatWhoseOldLinksExpired(linksWorkAgain: false)

        app.buttons.matching(identifier: "voicePlayButton").firstMatch.tap()
        XCTAssertTrue(app.staticTexts[Self.playbackFailure].waitForExistence(timeout: 15), "it failed in silence")
        XCTAssertFalse(try mediaStatuses("m0/voice.m4a").contains(200))
        // Links that stay dead must not be asked for over and over.
        let asked = try requestedPaths().filter { $0.contains("/messages?") }.count
        XCTAssertLessThan(asked, 20, "it kept asking for fresh links")
    }

    // #9 — only the playing message follows the clock: its time still moves, can be dragged and stops.
    func test9ThePlayingVoiceMessageShowsItsTimeMovingAndCanBeScrubbed() throws {
        try setMessages([["type": "Voice"], ["type": "Voice"], ["type": "Voice"]])   // 30 s each
        launch()
        openCurrentBook()
        let play = app.buttons.matching(identifier: "voicePlayButton")
        XCTAssertTrue(play.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(play.count, 3)
        let elapsed = app.staticTexts["voiceElapsed"], lengths = app.staticTexts.matching(identifier: "voiceLength")
        XCTAssertFalse(elapsed.exists)

        play.element(boundBy: 1).tap()
        XCTAssertTrue(elapsed.waitForExistence(timeout: 5), "nothing shows it's playing")
        let moving = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label >= '0:02' AND label < '0:20'"), object: elapsed)
        XCTAssertEqual(XCTWaiter().wait(for: [moving], timeout: 12), .completed, "the time isn't moving: \(elapsed.label)")
        XCTAssertEqual(lengths.allElementsBoundByIndex.map(\.label), ["0:30", "0:30"], "the others keep showing their length")

        // Drag along the bar, which is just above the time.
        let from = elapsed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: -18))
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: 70, dy: 0)))
        let jumped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label >= '0:10'"), object: elapsed)
        XCTAssertEqual(XCTWaiter().wait(for: [jumped], timeout: 5), .completed, "dragging didn't move it: \(elapsed.label)")

        play.element(boundBy: 1).tap()   // pause
        XCTAssertTrue(waitForDisappearance(elapsed), "it didn't stop")
        XCTAssertEqual(lengths.count, 3)
    }

    /// The bug (#191): once zoomed, the photo couldn't be dragged, so its sides were unreachable.
    /// The viewer reports the visible horizontal slice of the photo ("visible=0.00-1.00" is the
    /// whole width), so this proves a zoomed photo pans all the way to each edge.
    func testAZoomedPhotoPansToBothEdgesAndPullsDownToClose() throws {
        try setMessages([["type": "Photo"], "after the photo"])
        launch()
        openCurrentBook()
        let viewer = openPhotoViewer()

        viewer.pinch(withScale: 3, velocity: 2)
        let zoomed = NSPredicate(format: "NOT (value CONTAINS 'zoom=1.00') AND NOT (value CONTAINS 'visible=0.00-1.00')")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: zoomed, object: viewer)], timeout: 5),
                       .completed, "pinch didn't zoom: \(viewer.value ?? "nil")")

        for _ in 0..<6 { viewer.swipeRight() }
        XCTAssertTrue(waitForValue(of: viewer, containing: "visible=0.00-"),
                      "a zoomed photo couldn't be panned to its left edge: \(viewer.value ?? "nil")")
        for _ in 0..<8 { viewer.swipeLeft() }
        XCTAssertTrue(waitForValue(of: viewer, containing: "-1.00"),
                      "a zoomed photo couldn't be panned to its right edge: \(viewer.value ?? "nil")")

        // Pull-down must not close a zoomed photo (it pans instead)…
        viewer.swipeDown()
        XCTAssertTrue(viewer.exists, "pulling down on a zoomed photo closed the viewer")

        // …double-tap returns to 1×, and then pull-down closes.
        viewer.doubleTap()
        XCTAssertTrue(waitForValue(of: viewer, containing: "zoom=1.00"), "double-tap didn't zoom back out")
        viewer.swipeDown()
        XCTAssertTrue(waitForDisappearance(viewer), "pull-down at 1× didn't close the viewer")
    }

    func testDoubleTapZoomsInOnAPhoto() throws {
        try setMessages([["type": "Photo"]])
        launch()
        openCurrentBook()
        let viewer = openPhotoViewer()
        viewer.doubleTap()
        let zoomed = NSPredicate(format: "NOT (value CONTAINS 'zoom=1.00')")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: zoomed, object: viewer)], timeout: 5),
                       .completed, "double-tap didn't zoom in")
        app.buttons["viewerClose"].tap()
        XCTAssertTrue(waitForDisappearance(viewer))
    }

    /// Messages' model: press-and-hold a photo → "Save to Photos". The other save is
    /// "Save Message" (matching the Saved Messages screen), so the two never share a name.
    func testSaveToPhotosFromThePhotoMenu() throws {
        try setMessages([["type": "Photo"]])
        launch()
        openCurrentBook()
        let bubble = app.buttons["photoMessage"].firstMatch
        XCTAssertTrue(bubble.waitForExistence(timeout: 10))
        bubble.press(forDuration: 0.8)

        let save = app.buttons["Save to Photos"]
        XCTAssertTrue(save.waitForExistence(timeout: 5), "photo menu has no Save to Photos")
        XCTAssertTrue(app.buttons["Save Message"].exists, "saving to Saved Messages should be named Save Message")
        XCTAssertFalse(app.buttons["Save"].exists, "a bare 'Save' would be ambiguous next to Save to Photos")
        save.tap()
        // First use asks for add-only Photos access and the save carries on once it's answered;
        // with access already granted the toast shows at once and only lasts 2s — so watch for
        // either rather than waiting out an alert that may never come.
        let toast = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Saved to Photos'")).firstMatch
        // (Not SystemAlerts.dismissAny: after answering it waits 2s for a follow-up prompt, which
        // is exactly the toast's lifetime.)
        let photosAlert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        var sawToast = false
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline && !sawToast {
            if toast.exists { sawToast = true; break }
            // firstMatch: iOS 27.2 lists the Allow button twice (see SystemAlerts).
            if photosAlert.exists, photosAlert.buttons["Allow"].exists { photosAlert.buttons["Allow"].firstMatch.tap() }
        }
        XCTAssertTrue(sawToast, "no Saved to Photos confirmation")
    }

    /// Text messages get no Save to Photos.
    func testTextMessagesHaveNoSaveToPhotos() throws {
        launch()
        openCurrentBook()
        let text = app.staticTexts["First seeded message"]
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        text.press(forDuration: 0.8)
        let saveMessage = app.buttons["Save Message"]
        XCTAssertTrue(saveMessage.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Save to Photos"].exists)

        // Same words as the screen it lands in: "Save Message" → "Message saved" → Saved Messages.
        saveMessage.tap()
        let toast = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Message saved'")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 5), "no 'Message saved' confirmation")
    }

    /// The viewer's Share button opens the system sheet on the downloaded original.
    func testThePhotoViewerSharesTheImage() throws {
        try setMessages([["type": "Photo"]])
        launch()
        openCurrentBook()
        _ = openPhotoViewer()
        app.buttons["viewerShare"].tap()
        let sheetAppeared = app.otherElements["ActivityListView"].waitForExistence(timeout: 10)
            || app.buttons["Save Image"].waitForExistence(timeout: 2)
            || app.cells["Save Image"].exists
        XCTAssertTrue(sheetAppeared, "share sheet never appeared")
    }

    /// Tapping a photo opens the viewer on THAT photo; swiping pages through every photo in the
    /// chat, oldest → newest, stopping at the ends.
    func testSwipingPagesThroughTheChatsPhotos() throws {
        try setMessages([["type": "Photo"], ["type": "Photo"], ["type": "Photo"]])
        launch()
        openCurrentBook()

        let bubbles = app.buttons.matching(identifier: "photoMessage")
        XCTAssertTrue(bubbles.element(boundBy: 2).waitForExistence(timeout: 15), "three photo bubbles never rendered")
        let lastBubble = bubbles.element(boundBy: bubbles.count - 1)
        lastBubble.tap()   // the newest photo → the last page
        XCTAssertTrue(app.staticTexts["photoCounter"].waitForExistence(timeout: 10))
        guard let (start, total) = counterPosition(), total >= 3 else {
            return XCTFail("expected at least 3 photos, got \(app.staticTexts["photoCounter"].label)")
        }
        XCTAssertEqual(start, total, "tapping the newest photo should open on the last page")

        let viewer = app.descendants(matching: .any)["fullScreenImage"].firstMatch
        viewer.swipeLeft()
        XCTAssertTrue(waitForCounter("\(total) of \(total)"), "paged past the last photo")
        XCTAssertTrue(page({ viewer.swipeRight() }, to: "\(total - 1) of \(total)"), "swipe right didn't move to the previous photo")
        XCTAssertTrue(page({ viewer.swipeRight() }, to: "\(total - 2) of \(total)"))
        XCTAssertTrue(page({ viewer.swipeLeft() }, to: "\(total - 1) of \(total)"), "swipe left didn't move to the next photo")
    }

    /// Zoomed in, sideways swipes pan the photo — even past its edge they must not flip to
    /// another photo (reading the side of a zoomed list). Back at 1×, a swipe pages again.
    func testAZoomedPhotoPansInsteadOfPaging() throws {
        try setMessages([["type": "Photo"], ["type": "Photo"]])
        launch()
        openCurrentBook()

        let bubbles = app.buttons.matching(identifier: "photoMessage")
        XCTAssertTrue(bubbles.element(boundBy: 1).waitForExistence(timeout: 15))
        bubbles.element(boundBy: 0).tap()
        let counter = app.staticTexts["photoCounter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 10), "viewer didn't open with a counter")
        guard let (start, total) = counterPosition(), start < total else {
            return XCTFail("need a photo after the opened one, got \(counter.label)")
        }

        let viewer = app.descendants(matching: .any)["fullScreenImage"].firstMatch
        viewer.doubleTap()
        XCTAssertFalse(waitForValue(of: viewer, containing: "zoom=1.00", timeout: 1), "double-tap didn't zoom")
        for _ in 0..<6 { viewer.swipeLeft() }   // well past the right edge
        XCTAssertTrue(waitForValue(of: viewer, containing: "-1.00"), "didn't reach the right edge")
        XCTAssertTrue(waitForCounter("\(start) of \(total)"), "a zoomed swipe paged to another photo: \(counter.label)")

        viewer.doubleTap()   // back to 1×, and now a swipe pages
        XCTAssertTrue(waitForValue(of: viewer, containing: "zoom=1.00"))
        viewer.swipeLeft()
        XCTAssertTrue(waitForCounter("\(start + 1) of \(total)"), "at 1× a swipe should page: \(counter.label)")
    }

}
