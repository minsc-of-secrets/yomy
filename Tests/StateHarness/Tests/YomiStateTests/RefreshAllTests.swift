import XCTest
import SwiftData
@testable import YomiState

final class RefreshAllTests: XCTestCase {
    @MainActor
    private func makeContainer() throws -> (ModelContainer, ModelContext) {
        let container = try ModelContainer(for: Feed.self, Article.self, Category.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return (container, container.mainContext)
    }

    private func parsed(_ prefix: String, count: Int) -> ParsedFeed {
        ParsedFeed(title: prefix, siteURL: "https://\(prefix).example", articles: (0..<count).map {
            ParsedArticle(guid: "\(prefix)-\($0)", url: "https://\(prefix).example/\($0)", title: "\(prefix) \($0)",
                          summary: "", imageURL: nil, author: "", publishedAt: Date())
        })
    }

    @MainActor
    func testRefreshAllPersistsEveryFeedWithFewSaves() async throws {
        let (container, context) = try makeContainer()
        let feeds = ["a", "b", "c"].map { Feed(url: "https://\($0).example/rss", title: $0) }
        feeds.forEach(context.insert)
        try context.save()

        var saveCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: context, queue: nil
        ) { _ in saveCount += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        let service = FeedService(
            fetchFeed: { url in self.parsed(URL(string: url)!.host!.components(separatedBy: ".")[0], count: 12) },
            fetchImage: { articleURL in articleURL.hasSuffix("/0") ? "" : articleURL + ".png" }
        )
        await service.refreshAll(feeds: feeds, context: context)

        let rows = try ModelContext(container).fetch(FetchDescriptor<Article>())
        XCTAssertEqual(rows.count, 36)
        XCTAssertTrue(rows.allSatisfy { $0.imageURL != nil }, "Every looked-up image must be persisted")
        // A page with no image is recorded as "" and is not looked up again.
        XCTAssertEqual(rows.filter { $0.imageURL == "" }.count, 3)
        XCTAssertTrue(feeds.allSatisfy { $0.fetchedAt != nil })
        // Saving per feed or per article (3 / 36+ saves) re-runs every @Query and causes the
        // scroll jank this guards against. Fast responses coalesce into a handful of saves.
        XCTAssertGreaterThan(saveCount, 0)
        XCTAssertLessThanOrEqual(saveCount, 3, "Saves during refresh must be coalesced")
    }

    @MainActor
    func testRefreshAllPersistsFastFeedsWhileSlowFeedIsPending() async throws {
        let (container, context) = try makeContainer()
        let fast = Feed(url: "https://a.example/rss", title: "a")
        let slow = Feed(url: "https://b.example/rss", title: "b")
        context.insert(fast)
        context.insert(slow)
        try context.save()

        var slowContinuation: CheckedContinuation<Void, Never>?
        var lookups: [String] = []
        let service = FeedService(fetchFeed: { url in
            let prefix = URL(string: url)!.host!.components(separatedBy: ".")[0]
            if prefix == "b" {
                await withCheckedContinuation { continuation in
                    Task { @MainActor in slowContinuation = continuation }
                }
            }
            return self.parsed(prefix, count: 2)
        }, fetchImage: { articleURL in
            await MainActor.run { lookups.append(articleURL) }
            return articleURL + ".png"
        })
        let refresh = Task { await service.refreshAll(feeds: [fast, slow], context: context) }

        // The fast feed's articles and image lookups must not wait for the slow feed.
        var persisted: [Article] = []
        for _ in 0..<1_000 {
            persisted = try ModelContext(container).fetch(FetchDescriptor<Article>())
            if !persisted.isEmpty && lookups.count == 2 && slowContinuation != nil { break }
            await Task.yield()
        }
        XCTAssertEqual(persisted.count, 2)
        XCTAssertTrue(persisted.allSatisfy { $0.guid.hasPrefix("a-") })
        XCTAssertEqual(Set(lookups), ["https://a.example/0", "https://a.example/1"])

        while slowContinuation == nil { await Task.yield() }
        slowContinuation?.resume()
        await refresh.value
        let rows = try ModelContext(container).fetch(FetchDescriptor<Article>())
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.imageURL == $0.url + ".png" })
    }

    @MainActor
    func testKnownImagelessArticlesAreNotFetchedAgain() async throws {
        let (container, context) = try makeContainer()
        defer { withExtendedLifetime(container) {} }
        let feed = Feed(url: "https://a.example/rss", title: "a")
        context.insert(feed)
        try context.save()

        var lookups: [String] = []
        let service = FeedService(
            fetchFeed: { _ in self.parsed("a", count: 3) },
            fetchImage: { articleURL in
                await MainActor.run { lookups.append(articleURL) }
                return ""
            }
        )
        await service.refreshAll(feeds: [feed], context: context)
        XCTAssertEqual(lookups.count, 3)
        await service.refreshAll(feeds: [feed], context: context)
        XCTAssertEqual(lookups.count, 3, "Articles already known to have no image must not be re-fetched")
    }

    @MainActor
    func testRefreshAllSkipsFeedUnsubscribedWhileFetching() async throws {
        let (container, context) = try makeContainer()
        let kept = Feed(url: "https://a.example/rss", title: "a")
        let dropped = Feed(url: "https://b.example/rss", title: "b")
        context.insert(kept)
        context.insert(dropped)
        try context.save()

        var pending: [CheckedContinuation<Void, Never>] = []
        let service = FeedService(fetchFeed: { url in
            await withCheckedContinuation { continuation in
                Task { @MainActor in pending.append(continuation) }
            }
            return self.parsed(URL(string: url)!.host!.components(separatedBy: ".")[0], count: 2)
        })
        let refresh = Task { await service.refreshAll(feeds: [kept, dropped], context: context) }
        while pending.count < 2 { await Task.yield() }
        try service.unsubscribe(dropped, keepSavedArticles: false, context: context)
        pending.forEach { $0.resume() }
        await refresh.value

        let rows = try ModelContext(container).fetch(FetchDescriptor<Article>())
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.guid.hasPrefix("a-") })
    }
}
