import Foundation

/// What a media link says about itself. The server hands out each photo, video and voice file as a
/// signed Azure link that stops working at the time in its `se` parameter (a week at most).
enum MediaLink {
    /// Renew a little early: a link with seconds left can run out while the file is downloading.
    static let margin: TimeInterval = 60

    static func expiry(of url: URL) -> Date? {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "se" })?.value else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }

    /// False for a link with no expiry in it (a local file, a book cover from Google).
    static func isExpired(_ url: URL, now: Date = Date()) -> Bool {
        guard let expiry = expiry(of: url) else { return false }
        return expiry.timeIntervalSince(now) <= margin
    }

    /// The file a link points at, whatever its signature: the link without its query.
    static func file(_ link: String) -> String {
        String(link.prefix { $0 != "?" && $0 != "#" })
    }
}

/// #300 — hands out links that still work. The saved chat keeps each message's link from the last
/// time it was fetched, and opening a chat re-fetches only its newest page: anything older held a
/// dead link, so old voice messages, photos and videos silently stopped loading.
///
/// A fresh link comes with a fresh copy of the message, so this re-fetches the page of history the
/// message is on. That page brings fresh links for its neighbours too, and requests take turns, so
/// a screenful of old photos costs one request, not one each.
@MainActor
final class MediaLinks {
    static let shared = MediaLinks(
        fetch: { try await APIClient.shared.getMessages(bookId: $0, before: $1) },
        hasNetwork: { NetworkReachability.shared.hasNetworkPath })

    /// The chat on screen: finds a message by the file its link points at, and takes fresh copies.
    struct Chat {
        let bookId: UUID
        let message: (_ file: String) -> Message?
        let adopt: ([Message]) -> Void
    }
    var openChat: Chat?

    /// A file whose fresh link didn't help isn't asked about again for this long.
    static let askAgainAfter: TimeInterval = 30

    private let fetch: (_ bookId: UUID, _ before: Date) async throws -> [Message]
    private let hasNetwork: () -> Bool
    private var links: [String: (url: URL, at: Date)] = [:]   // file → newest link fetched here
    private var lastTurn: Task<Void, Never>?
    private var failures = 0

    init(fetch: @escaping (UUID, Date) async throws -> [Message], hasNetwork: @escaping () -> Bool) {
        self.fetch = fetch
        self.hasNetwork = hasNetwork
    }

    /// `url` itself while it's good; a fresh link once it has expired. Falls back to `url` when no
    /// fresh one can be had, so the caller fails the way it always did.
    func usable(_ url: URL) async -> URL {
        guard MediaLink.isExpired(url) else { return url }
        return await replacement(for: url) ?? url
    }

    /// A different, working link to the same file, or nil. For a link that has expired or that just
    /// failed. The message is looked up in the open chat unless the caller knows where it is.
    func replacement(for url: URL, bookId: UUID? = nil, sentAt: Date? = nil) async -> URL? {
        let file = MediaLink.file(url.absoluteString)
        guard !url.isFileURL, hasNetwork(),
              let bookId = bookId ?? openChat?.bookId,
              let sentAt = sentAt ?? openChat?.message(file)?.sentAt else { return nil }
        let failuresBefore = failures
        let previous = lastTurn
        let turn = Task { () -> URL? in
            await previous?.value
            if let known = self.good(file, instead: url) { return known }   // came with a neighbour's page
            // Just fetched, and still no good: the server has nothing better yet. Without this, a photo
            // whose new link is dead on arrival reloads because its link changed, and asks forever.
            if let last = self.links[file], Date().timeIntervalSince(last.at) < Self.askAgainAfter { return nil }
            // The request ahead of this one failed; asking again right away would only queue up more.
            guard self.failures == failuresBefore else { return nil }
            do {
                // Pages hold messages sent before a time, so just after this one puts it first.
                let page = try await self.fetch(bookId, sentAt.addingTimeInterval(1))
                self.remember(page, bookId: bookId)
            } catch {
                self.failures += 1
            }
            return self.good(file, instead: url)
        }
        lastTurn = Task { _ = await turn.value }
        return await turn.value
    }

    private func good(_ file: String, instead url: URL) -> URL? {
        guard let link = links[file]?.url, link != url, !MediaLink.isExpired(link) else { return nil }
        return link
    }

    private func remember(_ page: [Message], bookId: UUID) {
        if links.count > 2000 { links.removeAll() }
        for message in page {
            guard let link = message.mediaUrl, let url = URL(string: link) else { continue }
            links[MediaLink.file(link)] = (url, Date())
        }
        if let openChat, openChat.bookId == bookId { openChat.adopt(page) }
    }
}
