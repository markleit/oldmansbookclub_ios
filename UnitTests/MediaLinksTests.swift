import XCTest
@testable import OldMansBookClub

/// #300 — old voice messages, photos and videos stopped loading because the saved chat kept links
/// that had expired. These cover the part that decides a link is dead and gets a live one.
@MainActor
final class MediaLinksTests: XCTestCase {
    private struct Offline: Error {}

    private var requests: [Date] = []
    private var adopted: [[Message]] = []

    private func link(_ file: String, expiresIn seconds: TimeInterval, sig: String = "a") -> String {
        let se = ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds))
            .replacingOccurrences(of: ":", with: "%3A")
        return "https://store.example/club-media/\(file)?sv=2026&se=\(se)&sig=\(sig)%2Bx%3D"
    }

    private func url(_ file: String, expiresIn seconds: TimeInterval, sig: String = "a") -> URL {
        URL(string: link(file, expiresIn: seconds, sig: sig))!
    }

    /// A chat holding voice messages 0, 1, 2… (one a minute), every saved link expired.
    private func staleChat(_ count: Int) -> [Message] {
        (0..<count).map {
            Fixture.message(type: .voice, secondsAfterEpoch: Double($0) * 60, mediaUrl: link("\($0).m4a", expiresIn: -3600))
        }
    }

    /// `serve` answers each request for a page; the open chat is `messages`.
    private func links(_ messages: [Message], network: Bool = true,
                       serve: @escaping ([Message]) throws -> [Message]) -> MediaLinks {
        let links = MediaLinks(fetch: { [unowned self] _, before in
            self.requests.append(before)
            await Task.yield()
            return try serve(messages.filter { $0.sentAt < before })
        }, hasNetwork: { network })
        links.openChat = MediaLinks.Chat(
            bookId: Fixture.bookId,
            message: { file in messages.first { $0.mediaUrl.map(MediaLink.file) == file } },
            adopt: { [unowned self] in self.adopted.append($0) })
        return links
    }

    /// The server's copies: the same messages with links good for an hour.
    private func renewed(_ page: [Message]) -> [Message] {
        page.map { message in
            var copy = message
            copy.mediaUrl = link(String(MediaLink.file(message.mediaUrl!).split(separator: "/").last!), expiresIn: 3600, sig: "new")
            return copy
        }
    }

    /// Every message's link asked for together, all waiting before the first request is answered:
    /// main-actor tasks start in the order they're made, ahead of the request the first one makes.
    private func askAtOnce<T>(_ messages: some Sequence<Message>, _ ask: @escaping @MainActor (URL) async -> T) async -> [T] {
        let tasks = messages.map { message in Task { @MainActor in await ask(URL(string: message.mediaUrl!)!) } }
        var results: [T] = []
        for task in tasks { results.append(await task.value) }
        return results
    }

    // MARK: reading a link

    func testALinksExpiryIsReadFromIt() {
        XCTAssertFalse(MediaLink.isExpired(url("a.m4a", expiresIn: 3600)))
        XCTAssertTrue(MediaLink.isExpired(url("a.m4a", expiresIn: -1)))
        XCTAssertTrue(MediaLink.isExpired(url("a.m4a", expiresIn: 30)), "about to run out mid-download")
    }

    func testALinkWithoutAnExpiryNeverExpires() {
        for link in ["file:///tmp/take.m4a", "https://books.google.com/books/content?id=abc", "https://store.example/a.m4a"] {
            XCTAssertFalse(MediaLink.isExpired(URL(string: link)!), link)
        }
    }

    // MARK: getting a live one

    func testAGoodLinkIsUsedAsItIsWithoutAskingTheServer() async {
        let good = url("0.m4a", expiresIn: 3600)
        let result = await links(staleChat(1), serve: renewed).usable(good)
        XCTAssertEqual(result, good)
        XCTAssertTrue(requests.isEmpty)
    }

    func testAnExpiredLinkIsReplacedAndTheChatTakesTheFreshCopies() async {
        let chat = staleChat(3)
        let result = await links(chat, serve: renewed).usable(URL(string: chat[1].mediaUrl!)!)

        XCTAssertFalse(MediaLink.isExpired(result))
        XCTAssertEqual(MediaLink.file(result.absoluteString), MediaLink.file(chat[1].mediaUrl!))
        XCTAssertEqual(requests, [chat[1].sentAt.addingTimeInterval(1)], "the page starting at that message")
        XCTAssertEqual(adopted.first?.map(\.id), [chat[0].id, chat[1].id])
    }

    func testAScreenfulOfExpiredLinksCostsOneRequest() async {
        let chat = staleChat(8)
        let links = links(chat, serve: renewed)
        // Newest first: its page covers the seven before it.
        let results = await askAtOnce(chat.reversed()) { await links.usable($0) }
        XCTAssertEqual(results.filter { MediaLink.isExpired($0) }, [])
        XCTAssertEqual(Set(results.map { MediaLink.file($0.absoluteString) }).count, 8)
        XCTAssertEqual(requests.count, 1)
    }

    func testALinkThatFailedWhileStillInDateIsReplacedToo() async {
        // A phone whose clock is wrong thinks a dead link is fine; the failure is the evidence.
        let failed = url("0.m4a", expiresIn: 3600, sig: "refused")
        let result = await links(staleChat(1), serve: renewed).replacement(for: failed)
        XCTAssertNotNil(result)
        XCTAssertNotEqual(result, failed)
    }

    // MARK: when there isn't one

    func testWhenTheServerCannotBeReachedTheWaitingRequestsDoNotEachTry() async {
        let chat = staleChat(5)
        let links = links(chat) { _ in throw Offline() }
        let results = await askAtOnce(chat) { await links.replacement(for: $0) }
        XCTAssertEqual(results, [nil, nil, nil, nil, nil])
        XCTAssertEqual(requests.count, 1)

        _ = await links.replacement(for: URL(string: chat[0].mediaUrl!)!)
        XCTAssertEqual(requests.count, 2, "a later tap tries again")
    }

    func testWithNoNetworkItFailsAtOnce() async {
        let chat = staleChat(1)
        let result = await links(chat, network: false, serve: renewed).replacement(for: URL(string: chat[0].mediaUrl!)!)
        XCTAssertNil(result)
        XCTAssertTrue(requests.isEmpty)
    }

    func testAServerThatOnlyHasExpiredLinksGivesNone() async {
        let chat = staleChat(1)
        let result = await links(chat, serve: { $0 }).replacement(for: URL(string: chat[0].mediaUrl!)!)
        XCTAssertNil(result)
    }

    func testALinkThatIsDeadOnArrivalIsNotAskedForAgainStraightAway() async {
        // The new (dead) link changes the photo's URL, which makes the photo load again.
        let chat = staleChat(1)
        let links = links(chat, serve: { page in page.map { var m = $0; m.mediaUrl = self.link("0.m4a", expiresIn: -1, sig: "\(UUID())"); return m } })
        for _ in 0..<5 {
            let result = await links.replacement(for: self.url("0.m4a", expiresIn: -1, sig: "\(UUID())"))
            XCTAssertNil(result)
        }
        XCTAssertEqual(requests.count, 1)
    }

    func testADeletedMessageHasNoLink() async {
        let chat = staleChat(1)
        let result = await links(chat, serve: { $0.map { var m = $0; m.mediaUrl = nil; m.isDeleted = true; return m } })
            .replacement(for: URL(string: chat[0].mediaUrl!)!)
        XCTAssertNil(result)
        XCTAssertEqual(adopted.first?.first?.isDeleted, true, "the chat learns it was deleted")
    }

    // MARK: the saved chat

    func testFreshCopiesReplaceTheOnesHeldAndAddNothing() {
        let chat = staleChat(3)
        let stranger = Fixture.message(body: "not loaded here")
        let result = ChatCache.refresh(chat, from: renewed([chat[1]]) + [stranger])

        XCTAssertEqual(result.map(\.id), chat.map(\.id))
        XCTAssertEqual(result.map { MediaLink.isExpired(URL(string: $0.mediaUrl!)!) }, [true, false, true])
    }
}
