import Combine
import Foundation
#if DEBUG
import notify
#endif

/// #20 — whether to tell people there's no connection, for every screen. iOS knows at once when the
/// phone has no network; a request takes up to 30 s to find out, because it waits for one.
///
/// This only decides what to *say*. Requests still go out: if iOS is wrong about the network they get
/// through, and otherwise they're already waiting when it comes back.
@MainActor
final class Connectivity: ObservableObject {
    static let shared: Connectivity = {
        #if DEBUG
        // A simulator can't turn its network off: `-uiTestNoNetwork YES` says there's none until the test
        // posts the notification below. (Not for a set time: a slow machine used it up before looking.)
        if UserDefaults.standard.bool(forKey: "uiTestNoNetwork") {
            var isBack = false
            let test = Connectivity(hasNetwork: { isBack })
            var token: Int32 = 0
            notify_register_dispatch("com.markleit.oldmansbookclub.uitest.networkBack", &token, .main) { _ in
                MainActor.assumeIsolated {
                    isBack = true
                    test.networkReturned()
                }
            }
            return test
        }
        #endif
        let live = Connectivity(hasNetwork: { NetworkReachability.shared.hasNetworkPath })
        live.listen()
        return live
    }()

    /// The phone has no network, and has had none for longer than a change from Wi-Fi to cellular.
    @Published private(set) var noConnection = false
    /// The network just came back.
    let cameBack = PassthroughSubject<Void, Never>()

    private let hasNetwork: () -> Bool
    private let grace: TimeInterval
    private var pending: Task<Void, Never>?

    init(hasNetwork: @escaping () -> Bool, grace: TimeInterval = 1) {
        self.hasNetwork = hasNetwork
        self.grace = grace
        if !hasNetwork() { noConnection = true }   // opened with no signal: nothing to wait for
    }

    private func listen() {
        NetworkReachability.shared.onBecameUnreachable { Task { @MainActor in self.networkLost() } }
        NetworkReachability.shared.onBecameReachable { Task { @MainActor in self.networkReturned() } }
        // An answer from the server settles it, whatever iOS thinks of the network.
        NotificationCenter.default.addObserver(forName: .apiServerReachable, object: nil, queue: nil) { _ in
            Task { @MainActor in self.serverAnswered() }
        }
    }

    func networkLost() {
        pending?.cancel()
        pending = Task { [grace] in
            try? await Task.sleep(for: .seconds(grace))
            guard !Task.isCancelled, !self.hasNetwork() else { return }
            if !self.noConnection { self.noConnection = true }
        }
    }

    func networkReturned() {
        serverAnswered()
        cameBack.send()
    }

    func serverAnswered() {
        pending?.cancel()
        if noConnection { noConnection = false }
    }
}

/// #20/#121 — tries a failed load again until it works: sooner at first, then every half minute. For
/// when the server was the problem, which nothing tells the phone about when it's over.
@MainActor
final class LoadRetry {
    /// Seconds before each try; the last one repeats.
    static let delays: [TimeInterval] = [3, 5, 10, 20, 30]

    private let sleep: (TimeInterval) async throws -> Void
    private var tries = 0
    private var next: Task<Void, Never>?

    init(sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.sleep = sleep
    }

    /// The load failed: run `again` after a wait. Replaces a try already waiting.
    func failed(again: @escaping @MainActor () async -> Void) {
        next?.cancel()
        let delay = Self.delays[min(tries, Self.delays.count - 1)]
        tries += 1
        next = Task {
            // A little spread, so a server that comes back isn't met by every phone at once.
            do { try await sleep(delay * Double.random(in: 1...1.2)) } catch { return }
            guard !Task.isCancelled else { return }
            // In its own task: `again` fails by calling `failed`, which cancels this one.
            Task { await again() }
        }
    }

    /// It worked: nothing more to do, and the next failure starts from the shortest wait.
    func succeeded() {
        stop()
        tries = 0
    }

    /// The screen has gone.
    func stop() {
        next?.cancel()
        next = nil
    }
}

/// What a screen says when it can't show the latest.
enum ConnectionMessage {
    static func chat(noConnection: Bool, loadFailed: Bool, hasMessages: Bool) -> String? {
        guard let what = problem(noConnection: noConnection, loadFailed: loadFailed) else { return nil }
        return "\(what) — \(hasMessages ? "showing saved messages" : "messages will show when it's back")"
    }

    static func library(noConnection: Bool, loadFailed: Bool, hasBooks: Bool) -> String? {
        guard let what = problem(noConnection: noConnection, loadFailed: loadFailed) else { return nil }
        return "\(what) — \(hasBooks ? "showing saved library" : "your library will show when it's back")"
    }

    private static func problem(noConnection: Bool, loadFailed: Bool) -> String? {
        noConnection ? "No connection" : loadFailed ? "Can't reach the server" : nil
    }
}
