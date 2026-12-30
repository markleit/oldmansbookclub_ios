import UIKit

// #299, #301 — on some launches the app froze and iOS killed it. The device logs show the main thread
// redrawing the screen without end, but name only Apple's code: not which screen, nor what kept
// changing. FreezeWatch notices when the main thread stops answering and records what those logs
// can't say. It writes while the freeze is still going on, so the record survives the kill, and
// sends it on the next launch.

/// Decides from regular ticks whether the main thread has stopped answering. Time is passed in, and
/// must not stop while the phone sleeps.
struct FreezeDetector {
    enum Event: Equatable {
        case none
        case frozen(for: TimeInterval)
        case recovered(after: TimeInterval)
    }

    let threshold: TimeInterval
    /// Ticks further apart than this mean iOS had suspended the app, not that it was frozen.
    let suspendedGap: TimeInterval
    private var lastTick: TimeInterval?
    private var askedAt: TimeInterval?
    private var isFrozen = false

    init(threshold: TimeInterval, suspendedGap: TimeInterval) {
        self.threshold = threshold
        self.suspendedGap = suspendedGap
    }

    /// `answered`: the main thread has replied to the last question. `ask` puts the next one.
    mutating func tick(now: TimeInterval, answered: Bool, ask: () -> Void) -> Event {
        defer { lastTick = now }
        if let lastTick, now - lastTick > suspendedGap, !answered, askedAt != nil {
            askedAt = now   // give it a fresh chance to answer after waking
            return .none
        }
        guard let asked = askedAt else {
            askedAt = now
            ask()
            return .none
        }
        if answered {
            let wasFrozen = isFrozen
            isFrozen = false
            askedAt = now
            ask()
            return wasFrozen ? .recovered(after: now - asked) : .none
        }
        guard now - asked >= threshold else { return .none }
        isFrozen = true
        return .frozen(for: now - asked)
    }
}

/// How often each of our screens has been redrawn, counted from its `body`.
enum Redraws {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    static func note(_ view: String) {
        lock.lock(); defer { lock.unlock() }
        counts[view, default: 0] += 1
    }

    static func snapshot() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    /// What was redrawn since `earlier`, most first: "MessageRow ×120, Chat ×4".
    static func since(_ earlier: [String: Int]) -> [String] {
        snapshot()
            .compactMap { name, count in count > earlier[name, default: 0] ? (name, count - earlier[name, default: 0]) : nil }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .map { "\($0.0) ×\($0.1)" }
    }
}

/// One freeze, as saved on the phone and sent.
struct FreezeRecord: Codable, Equatable {
    var screen: String
    var startedAt: Date
    var seconds: Int
    /// False until the main thread answers again: still false on the next launch means it was killed.
    var recovered = false
    /// Our views redrawn during the freeze. Empty = the loop is inside Apple's layout code.
    var redraws: [String] = []
    /// Times the main thread went round its loop meanwhile: 0 = stuck in one piece of work.
    var passes = 0
    /// The layout as it changed from pass to pass (the latest few). Two alternating lines = the loop.
    var layouts: [String] = []
    var trail: String?
    var appVersion: String?
    var build: String?
    var osVersion: String?
    var deviceModel: String?

    /// A short stall that passed by itself isn't worth a report.
    var isWorthReporting: Bool { !recovered || seconds >= 5 }

    var summary: String {
        "App froze on \(screen) for \(seconds)s\(recovered ? "" : " and was closed")"
    }

    /// Everything that matters on one line: a repeat of a known freeze is filed as a comment, which
    /// carries only this.
    var oneLine: String {
        ["frozen \(seconds)s on \(screen)\(recovered ? ", recovered" : ", closed")",
         "loop passes \(passes)",
         "redrawn: \(redraws.isEmpty ? "none of our views" : redraws.prefix(6).joined(separator: ", "))",
         layouts.isEmpty ? nil : "layout: \(layouts.suffix(3).joined(separator: " / "))",
         trail.map { "trail: \($0)" }].compactMap { $0 }.joined(separator: " | ")
    }
}

/// @unchecked Sendable: `state` is only touched under `lock`, everything else on `queue`.
final class FreezeWatch: @unchecked Sendable {
    static let shared = FreezeWatch(
        file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("freeze.json"))

    private struct State {
        var answered = false
        var frozen = false
        var passes = 0
        var layouts: [String] = []
    }

    private let file: URL
    private let interval: TimeInterval
    private let queue = DispatchQueue(label: "freeze-watch", qos: .userInitiated)
    private let lock = NSLock()
    private var state = State()
    private var detector: FreezeDetector
    private var timer: DispatchSourceTimer?
    private var record: FreezeRecord?
    private var redrawsBefore: [String: Int] = [:]
    private let send: (FreezeRecord) async throws -> Void
    private let loopModes: [CFRunLoopMode]
    private var observer: CFRunLoopObserver?

    init(file: URL, interval: TimeInterval = 1, threshold: TimeInterval = 3, loopModes: [CFRunLoopMode] = [.commonModes],
         send: @escaping (FreezeRecord) async throws -> Void = FreezeWatch.report) {
        self.file = file
        self.interval = interval
        self.loopModes = loopModes
        self.send = send
        detector = FreezeDetector(threshold: threshold, suspendedGap: max(2.5, interval * 2.5))
    }

    /// Call once at launch, on the main thread. Sends what the last run left, then starts watching.
    @MainActor
    func start() {
        guard timer == nil else { return }
        Task.detached { await self.sendSaved() }

        // Runs on the main thread each time round its loop, even in the middle of these freezes (the
        // loop turns; it just never gets to anything else). Does nothing until a freeze is noticed.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeTimers.rawValue, true, 0) { [weak self] _, _ in
            self?.mainLoopPassed()
        }
        for mode in loopModes { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, mode) }
        self.observer = observer

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }

    private func locked<T>(_ body: (inout State) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&state)
    }

    // MARK: on `queue`

    private func tick() {
        // CLOCK_MONOTONIC_RAW keeps counting while the phone sleeps, so a suspension shows as a gap.
        let now = TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
        let event = detector.tick(now: now, answered: locked { $0.answered }) {
            locked { $0.answered = false }
            if record == nil { redrawsBefore = Redraws.snapshot() }
            DispatchQueue.main.async { self.locked { $0.answered = true } }
        }
        switch event {
        case .none:
            break
        case .frozen(let seconds):
            if record == nil {
                locked { $0.frozen = true; $0.passes = 0; $0.layouts = [] }
                record = Self.newRecord(startedAt: Date().addingTimeInterval(-seconds))
            }
            update(seconds: seconds)
            save()
        case .recovered(let seconds):
            update(seconds: seconds)
            locked { $0.frozen = false }
            record?.recovered = true
            save()
            record = nil
            Task.detached { await self.sendSaved() }
        }
    }

    private func update(seconds: TimeInterval) {
        let seen = locked { ($0.passes, $0.layouts) }
        record?.seconds = Int(seconds.rounded())
        record?.passes = seen.0
        record?.layouts = seen.1
        record?.redraws = Redraws.since(redrawsBefore)
    }

    private func save() {
        guard let record, let data = try? JSONEncoder().encode(record) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private static func newRecord(startedAt: Date) -> FreezeRecord {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary
        return FreezeRecord(
            screen: Breadcrumbs.screen, startedAt: startedAt, seconds: 0,
            trail: Breadcrumbs.trail(forPid: ProcessInfo.processInfo.processIdentifier),
            appVersion: info?["CFBundleShortVersionString"] as? String,
            build: info?["CFBundleVersion"] as? String,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            deviceModel: model)
    }

    // MARK: on the main thread, during a freeze

    private func mainLoopPassed() {
        guard locked({ $0.frozen }) else { return }
        let layout = MainActor.assumeIsolated { Self.layoutNow() }
        locked {
            $0.passes += 1
            guard $0.layouts.last != layout else { return }
            $0.layouts.append(layout)
            if $0.layouts.count > 8 { $0.layouts.removeFirst() }
        }
    }

    /// The measurements these loops have been about before (#175): the safe area, the navigation bar,
    /// and the scroll view between them.
    @MainActor
    private static func layoutNow() -> String {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow), var top = window.rootViewController else { return "no window" }
        while let next = top.presentedViewController { top = next }
        func n(_ value: CGFloat) -> String { String(format: "%.1f", value) }

        var parts = ["window \(n(window.bounds.width))x\(n(window.bounds.height))"]
        // Breadth first, and bounded: this runs on every pass of a loop that's already too busy.
        var pending: [UIView] = [top.view], looked = 0
        var foundBar = false, foundScroll = false
        while !pending.isEmpty, looked < 400, !(foundBar && foundScroll) {
            let view = pending.removeFirst()
            looked += 1
            if view.isHidden || view.window == nil { continue }
            if !foundBar, let bar = view as? UINavigationBar {
                foundBar = true
                parts.append("bar \(n(bar.frame.minY))+\(n(bar.frame.height))")
            } else if !foundScroll, let scroll = view as? UIScrollView, scroll.bounds.height > 200 {
                foundScroll = true
                let inset = scroll.adjustedContentInset
                parts.append("scroll \(n(scroll.bounds.width))x\(n(scroll.bounds.height)) at \(n(scroll.contentOffset.y))"
                    + " of \(n(scroll.contentSize.height)) inset \(n(inset.top))/\(n(inset.bottom))")
            }
            pending.append(contentsOf: view.subviews)
        }
        parts.append("safe \(n(top.view.safeAreaInsets.top))/\(n(top.view.safeAreaInsets.bottom))")
        return parts.joined(separator: " ")
    }

    // MARK: sending

    /// Sends the saved freeze, if there is one, and forgets it once the server has it.
    func sendSaved() async {
        guard let data = try? Data(contentsOf: file) else { return }
        guard let saved = try? JSONDecoder().decode(FreezeRecord.self, from: data), saved.isWorthReporting else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do { try await send(saved) } catch { return }   // signed out, or no network: next launch
        // Unless another freeze has been written over it meanwhile.
        if (try? Data(contentsOf: file)) == data { try? FileManager.default.removeItem(at: file) }
    }

    /// Filed like MetricKit's reports, as a "hang". One issue per screen and version: a stable
    /// signature makes repeats comments on it.
    static func report(_ record: FreezeRecord) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try await APIClient.shared.reportDiagnostic(APIClient.DiagnosticReport(
            kind: "hang", signature: signature(record), summary: record.summary,
            appVersion: record.appVersion, build: record.build, osVersion: record.osVersion,
            deviceModel: record.deviceModel,
            payloadJson: (try? encoder.encode(record)).map { String(decoding: $0, as: UTF8.self) },
            breadcrumbs: record.oneLine))
    }

    static func signature(_ record: FreezeRecord) -> String {
        let name = "freeze\(record.screen)\(record.appVersion ?? "")"
        return String(name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
    }
}
