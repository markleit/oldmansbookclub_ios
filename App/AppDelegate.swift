import UIKit
import UserNotifications

final class DeepLinkCoordinator: ObservableObject {
    static let shared = DeepLinkCoordinator()
    private init() {}
    @Published var pendingBookId: UUID?
    // The specific message the tapped notification was for. Published so an
    // already-open chat view (where .task(id:) won't re-fire) still reacts.
    // pendingMessageBookId records which book it belongs to, so a chat only
    // adopts a target meant for it.
    @Published var pendingMessageId: UUID?
    var pendingMessageBookId: UUID?
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Subscribe to MetricKit early so crash/hang diagnostics from the previous run are
        // delivered and auto-filed as GitHub issues (#100). Device-only; no-op in the simulator.
        DiagnosticsReporter.shared.start()
        // Screen/lifecycle trail attached to the crashed process's next MetricKit report.
        Breadcrumbs.start()
        // #299/#301 — notices a frozen main thread and records what was on screen and redrawing.
        FreezeWatch.shared.start()
        #if DEBUG
        // Lets a UI test freeze the real app (#299): `-uiTestFreezeOn Profile` stops the main thread
        // for good, a few seconds after that screen opens.
        if let screen = UserDefaults.standard.string(forKey: "uiTestFreezeOn") {
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
                guard Breadcrumbs.screen == screen else { return }
                timer.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { while true { Thread.sleep(forTimeInterval: 0.01) } }
            }
        }
        #endif
        // #273 — on a Mac, keep Metal's shader-cache locks from getting the app killed when hidden.
        MacSuspensionGuard.start()
        // #203 — send-path trail (also attached to in-app Feedback).
        SendLog.start()
        // #178 — hand the Share extension what it can't read from this app's own UserDefaults.
        // Re-published every launch so an install that predates the extension is covered too.
        ServerEnvironment.publishToSharedContainer()
        SharedContainer.defaults?.set(TokenStore.shared.registeredDeviceToken, forKey: SharedContainer.Key.deviceToken)
        // #204 — sending is app-wide: start the SendEngine now, which also runs when iOS launches
        // the app in the background just to report a finished transfer. It takes over anything 2.1
        // had queued, re-attaches to transfers iOS still holds, and sends whatever's ready.
        SendEngine.startLive()
        // 2.1's own background session, so a transfer it handed iOS before the update still reports
        // in (forwarded to the engine — see BackgroundUploadService).
        BackgroundUploadService.shared.activate()
        // Cold launch: notification payload is in launchOptions before any view exists
        if let notification = launchOptions?[.remoteNotification] as? [String: Any],
           let bookIdStr = notification["bookId"] as? String,
           let bookId = UUID(uuidString: bookIdStr) {
            let mid = (notification["messageId"] as? String).flatMap(UUID.init)
            DeepLinkCoordinator.shared.pendingMessageBookId = mid != nil ? bookId : nil
            DeepLinkCoordinator.shared.pendingMessageId = mid
            DeepLinkCoordinator.shared.pendingBookId = bookId
        }
        return true
    }

    // A new-message push (content-available:1) woke us in the background. Prefetch the message
    // into the chat cache so opening that chat is instant, then report the result so iOS keeps
    // scheduling our wakes. Best-effort — iOS throttles background execution.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let bookIdStr = userInfo["bookId"] as? String,
              let bookId = UUID(uuidString: bookIdStr) else {
            completionHandler(.noData)
            return
        }
        // Message pushes carry BOTH an alert and content-available:1, so in the foreground this
        // handler fires ALONGSIDE willPresent — bumping here too would double-count (#96). Only
        // bump from here when we're actually in the background, where willPresent doesn't fire.
        let inBackground = application.applicationState == .background
        Task {
            // Live-update the Library badge for a book you're not viewing (#96): a new-message
            // push is the only signal for a non-open book, so bump its unread count optimistically
            // (the next LibraryViewModel.load() → seed() reconciles to server truth).
            if inBackground, await ChatService.shared.activeBookId != bookId {
                await applyUnread(from: userInfo, bookId: bookId)
            }
            let gotNewData = await MessagePrefetcher.shared.prefetch(bookId: bookId)
            completionHandler(gotNewData ? .newData : .noData)
        }
    }

    // Move a book's unread count on a delivered message push, so Library badges update live
    // instead of only on pull-to-refresh / foreground (#96). Guarded to signed-in only; the
    // caller skips the currently-open book (it owns its own count while on screen, #87).
    //
    // The payload carries the recipient's real count for that book (#119), so this sets it
    // outright. Incrementing was a guess — it over-counted messages from blocked senders and
    // couldn't correct itself while backgrounded. The +1 remains only as a fallback for a push
    // that predates the server change.
    @MainActor
    private func applyUnread(from userInfo: [AnyHashable: Any], bookId: UUID) {
        guard TokenStore.shared.token != nil else { return }
        if let exact = (userInfo["bookUnread"] as? NSNumber)?.intValue, exact >= 0 {
            UnreadStore.shared.set(bookId: bookId, count: exact, writesBadge: false)
        } else {
            UnreadStore.shared.bump(bookId: bookId, by: 1, writesBadge: false)
        }
    }

    // The system relaunched us (or woke us) to finish delivering background upload events.
    // Hand the completion handler to the service; it's called once all events are delivered.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == URLSessionSendTransport.sessionIdentifier || ShareInbox.isShareSession(identifier) {
            // The share sheet's uploads (PR 10): take its messages into the outbox before reading
            // their results, so each result finds its message.
            if ShareInbox.isShareSession(identifier) {
                MainActor.assumeIsolated { SendEngine.shared.takeSharedMessages() }
            }
            // iOS may suspend the app as soon as this handler is called. A refused token (401)
            // still has to be refreshed and the message handed back to iOS, so the handler is
            // called only once nothing is on its way to iOS (#204, M9).
            SendEngine.liveTransport.setSystemCompletionHandler({
                MainActor.assumeIsolated {
                    SendEngine.shared.whenHandedOver { completionHandler() }
                }
            }, for: identifier)
        } else {
            BackgroundUploadService.shared.setBackgroundCompletionHandler(completionHandler, for: identifier)
        }
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task {
            // Retry a few times so a transient network blip doesn't leave the server with a stale
            // token until the next foreground (#25).
            for attempt in 0..<3 {
                do { try await APIClient.shared.registerDevice(token: token); return }
                catch {
                    if attempt == 2 { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {}


    // Called when user taps a notification
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let bookIdStr = userInfo["bookId"] as? String, let bookId = UUID(uuidString: bookIdStr) {
            let mid = (userInfo["messageId"] as? String).flatMap(UUID.init)
            DeepLinkCoordinator.shared.pendingMessageBookId = mid != nil ? bookId : nil
            DeepLinkCoordinator.shared.pendingMessageId = mid
            DeepLinkCoordinator.shared.pendingBookId = bookId
            // #94 Phase 3: the user is opening this book — warm its cache now so the chat is
            // ready by the time the view appears.
            Task { _ = await MessagePrefetcher.shared.prefetch(bookId: bookId) }
        }
        completionHandler()
    }

    // Suppress notification if the user is already viewing that chat; show for all others
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // The "waiting to send" reminder isn't shown while the app is open (#204 PR 7).
        if let options = SendReminder.foregroundOptions(for: notification.request.identifier) {
            completionHandler(options)
            return
        }
        let userInfo = notification.request.content.userInfo
        guard let bookIdStr = userInfo["bookId"] as? String,
              let bookId = UUID(uuidString: bookIdStr) else {
            completionHandler([.banner, .list, .sound, .badge])
            return
        }
        Task {
            let isOpen = await ChatService.shared.activeBookId == bookId
            completionHandler(isOpen ? [] : [.banner, .list, .sound, .badge])
            // Foreground push for a book you're not viewing → move its Library badge live (#96)
            // and warm its cache so tapping the banner opens instantly (#94 Phase 3).
            if !isOpen {
                await applyUnread(from: userInfo, bookId: bookId)
                _ = await MessagePrefetcher.shared.prefetch(bookId: bookId)
            }
        }
    }
}
