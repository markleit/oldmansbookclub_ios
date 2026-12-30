import XCTest
@testable import OldMansBookClub

/// #20 — "No connection" says what the phone knows, at once, without crying wolf.
@MainActor
final class ConnectivityTests: XCTestCase {
    private var network = true

    private func make(grace: TimeInterval = 0.05) -> Connectivity {
        Connectivity(hasNetwork: { [unowned self] in self.network }, grace: grace)
    }

    private func wait(_ seconds: TimeInterval) async { try? await Task.sleep(for: .seconds(seconds)) }

    func testOpeningWithNoSignalSaysSoStraightAway() {
        network = false
        XCTAssertTrue(make().noConnection)
        network = true
        XCTAssertFalse(make().noConnection)
    }

    func testLosingTheNetworkIsSaidWithinTheGracePeriod() async {
        let connectivity = make()
        network = false
        connectivity.networkLost()
        XCTAssertFalse(connectivity.noConnection, "not for a moment's gap")
        await wait(0.2)
        XCTAssertTrue(connectivity.noConnection)
    }

    func testChangingFromWifiToCellularSaysNothing() async {
        let connectivity = make(grace: 0.15)
        network = false
        connectivity.networkLost()
        await wait(0.03)
        network = true
        connectivity.networkReturned()
        await wait(0.3)
        XCTAssertFalse(connectivity.noConnection)
    }

    func testTheNetworkComingBackClearsItAndTellsTheScreens() {
        network = false
        let connectivity = make()
        var told = 0
        let watching = connectivity.cameBack.sink { told += 1 }
        network = true
        connectivity.networkReturned()
        XCTAssertFalse(connectivity.noConnection)
        XCTAssertEqual(told, 1)
        watching.cancel()
    }

    /// iOS can be wrong about the network (a VPN, a missed event). An answer from the server isn't.
    func testAnAnswerFromTheServerClearsItWhateverIosSays() {
        network = false
        let connectivity = make()
        connectivity.serverAnswered()
        XCTAssertFalse(connectivity.noConnection)
    }

    // MARK: what the screens say

    func testTheChatSaysWhichProblemItIs() {
        XCTAssertNil(ConnectionMessage.chat(noConnection: false, loadFailed: false, hasMessages: true))
        XCTAssertEqual(ConnectionMessage.chat(noConnection: true, loadFailed: false, hasMessages: true), "No connection — showing saved messages")
        XCTAssertEqual(ConnectionMessage.chat(noConnection: true, loadFailed: true, hasMessages: false), "No connection — messages will show when it's back")
        XCTAssertEqual(ConnectionMessage.chat(noConnection: false, loadFailed: true, hasMessages: true), "Can't reach the server — showing saved messages")
        XCTAssertEqual(ConnectionMessage.chat(noConnection: false, loadFailed: true, hasMessages: false), "Can't reach the server — messages will show when it's back")
    }

    func testTheLibrarySaysWhichProblemItIs() {
        XCTAssertNil(ConnectionMessage.library(noConnection: false, loadFailed: false, hasBooks: false))
        XCTAssertEqual(ConnectionMessage.library(noConnection: true, loadFailed: false, hasBooks: true), "No connection — showing saved library")
        XCTAssertEqual(ConnectionMessage.library(noConnection: false, loadFailed: true, hasBooks: false), "Can't reach the server — your library will show when it's back")
    }
}

/// #121 — a load that failed because the server was away tries again by itself.
@MainActor
final class LoadRetryTests: XCTestCase {
    private var waits: [TimeInterval] = []

    /// Waits pass at once; `stuck` ones never do (a try still waiting).
    private func make(stuck: Bool = false) -> LoadRetry {
        LoadRetry(sleep: { [unowned self] seconds in
            self.waits.append(seconds)
            if stuck { try await Task.sleep(for: .seconds(60)) }
        })
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    func testItKeepsTryingLessAndLessOftenUntilItWorks() async {
        let retry = make()
        var tries = 0
        func load() async {
            tries += 1
            if tries < 8 { retry.failed { await load() } } else { retry.succeeded() }
        }
        await load()
        for _ in 0..<20 { await settle() }

        XCTAssertEqual(tries, 8, "it stops once it works")
        XCTAssertEqual(waits.count, 7)
        for (wait, expected) in zip(waits, [3, 5, 10, 20, 30, 30, 30] as [TimeInterval]) {
            XCTAssertGreaterThanOrEqual(wait, expected)
            XCTAssertLessThanOrEqual(wait, expected * 1.2, "only a little spread")
        }
    }

    func testAfterItWorksTheNextFailureStartsFromTheShortestWait() async {
        let retry = make(stuck: true)
        for _ in 0..<4 { retry.failed {}; await settle() }
        retry.succeeded()
        retry.failed {}
        await settle()
        XCTAssertLessThanOrEqual(waits.last ?? 99, 3.6)
    }

    func testLeavingTheScreenStopsIt() async {
        var tried = false
        let retry = LoadRetry(sleep: { _ in try await Task.sleep(for: .milliseconds(30)) })
        retry.failed { tried = true }
        retry.stop()
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(tried)
    }

    func testOnlyOneTryIsEverWaiting() async {
        var tries = 0
        let retry = LoadRetry(sleep: { _ in try await Task.sleep(for: .milliseconds(30)) })
        for _ in 0..<5 { retry.failed { tries += 1 } }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(tries, 1)
    }
}
