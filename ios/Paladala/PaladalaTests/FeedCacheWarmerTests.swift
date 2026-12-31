import Combine
import XCTest
@testable import Paladala

/// Tests for `FeedCacheWarmer` (PR-A Task 3, audit items #6 and #14).
///
/// Uses a per-test `tmpDir` so the test cannot see (or be polluted by)
/// the production `Application Support/Paladala/` cache. The warmer
/// itself is `@MainActor`; `await` is needed on the init because the
/// method is actor-isolated.
final class FeedCacheWarmerTests: XCTestCase {
    var tmpDir: URL!
    var sut: FeedCacheWarmer!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FCWTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        // FeedCacheWarmer.init is `nonisolated` so the `static let shared`
        // initializer can call it from any context; the `await` here would
        // be a no-op warning.
        sut = FeedCacheWarmer(directory: tmpDir)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tmpDir)
        try await super.tearDown()
    }

    func testPaginationTracksTheCurrentTrailingIDsAfterFeedChanges() {
        let first = BiliVideo.testStub(bvid: "BV1")
        let second = BiliVideo.testStub(bvid: "BV2")
        let third = BiliVideo.testStub(bvid: "BV3")
        var feed = [first, second, third]
        XCTAssertFalse(feed.isNearEnd(first, within: 2))
        XCTAssertTrue(feed.isNearEnd(second, within: 2))
        XCTAssertTrue(feed.isNearEnd(first, within: 4))
        feed.removeLast()
        XCTAssertFalse(feed.isNearEnd(third, within: 2))
        XCTAssertTrue(feed.isNearEnd(first, within: 2))
        XCTAssertFalse(feed.isNearEnd(second, within: 0))
    }

    func test_seed_returnsNil_whenFileMissing() async {
        let cards = await sut.seedFromCache(key: "home")
        XCTAssertNil(cards)
    }

    func test_seed_returnsArray_whenFilePresentAndValid() async throws {
        let envelope = FeedSnapshotEnvelope(version: 1, cards: [
            BiliVideo.testStub(bvid: "BV1"),
            BiliVideo.testStub(bvid: "BV2"),
        ])
        let payload = try JSONEncoder().encode(envelope)
        try payload.write(to: tmpDir.appendingPathComponent("home.json"))
        let cards = await sut.seedFromCache(key: "home")
        XCTAssertEqual(cards?.map(\.bvid), ["BV1", "BV2"])
    }

    func test_seed_returnsNil_whenFileCorrupt() async throws {
        try "not-json".data(using: .utf8)!
            .write(to: tmpDir.appendingPathComponent("home.json"))
        let cards = await sut.seedFromCache(key: "home")
        XCTAssertNil(cards)
    }

    func test_seed_returnsNil_whenSchemaMigrated() async throws {
        let payload = """
            { "version": 99, "cards": [] }
            """.data(using: .utf8)!
        try payload.write(to: tmpDir.appendingPathComponent("home.json"))
        let cards = await sut.seedFromCache(key: "home")
        XCTAssertNil(cards)
    }

    @MainActor
    func testFirstSnapshotWriteCreatesTheCacheDirectory() async {
        let directory = tmpDir.appendingPathComponent("new-cache", isDirectory: true)
        let warmer = FeedCacheWarmer(directory: directory)
        let missing = await warmer.seedFromCache(key: "home")
        XCTAssertNil(missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        await warmer.write(cards: [BiliVideo.testStub(bvid: "cached")], key: "home").value
        let cached = await warmer.seedFromCache(key: "home")
        XCTAssertEqual(cached?.map(\.bvid), ["cached"])
    }

    @MainActor
    func testFinishedPreloadSeedsInitialModelAndSurvivesFailedRefresh() async {
        let cards = [BiliVideo.testStub(bvid: "early")]
        await sut.write(cards: cards, key: "home").value
        let preload = sut.startReading(key: "home")
        let launch = HomeFeedLaunch(preload: preload)
        _ = await preload.task.value
        let model = launch.model
        XCTAssertEqual(model.videos, cards)
        XCTAssertFalse(model.didBootstrap)

        // No second file read, even if the file is replaced while the app starts.
        await sut.write(cards: [BiliVideo.testStub(bvid: "later")], key: "home").value
        let repository = makeRepository(protocolClass: FailingHomeFeedProtocol.self)
        await launch.bootstrap(repository: repository, accountMid: 0)
        XCTAssertTrue(model === launch.model)
        XCTAssertEqual(model.videos, cards)
        XCTAssertTrue(model.didBootstrap)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testHomeNetworkFinishesWhileSnapshotReadIsPending() async {
        let model = HomeViewModel()
        let repository = makeRepository(protocolClass: FailingHomeFeedProtocol.self)
        let (snapshots, reader) = AsyncStream<[BiliVideo]>.makeStream()
        let networkFinished = expectation(description: "Home network load finished")
        let observation = model.$isLoading.dropFirst().first { !$0 }
            .sink { _ in networkFinished.fulfill() }
        defer { observation.cancel() }

        let load = Task {
            await model.bootstrap(repository: repository) {
                await snapshots.first { @Sendable _ in true }
            }
        }
        let outcome = await XCTWaiter.fulfillment(of: [networkFinished], timeout: 5)
        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(model.videos.isEmpty)

        reader.yield([BiliVideo.testStub(bvid: "cached")])
        reader.finish()
        await load.value
        XCTAssertEqual(model.videos.map(\.bvid), ["cached"])
        XCTAssertFalse(model.isShowingBundledFallback)
    }

    @MainActor
    func testHomeSnapshotPaintsDuringNetworkAndCancelledStartupCanRetry() async {
        let model = HomeViewModel()
        let repository = makeRepository(protocolClass: PendingHomeFeedProtocol.self)
        let cached = [BiliVideo.testStub(bvid: "cached")]
        let snapshotPainted = expectation(description: "Cached feed published")
        let observation = model.$videos.first { !$0.isEmpty }
            .sink { _ in snapshotPainted.fulfill() }
        defer { observation.cancel() }

        let load = Task { await model.bootstrap(repository: repository) { cached } }
        let outcome = await XCTWaiter.fulfillment(of: [snapshotPainted], timeout: 5)
        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(model.isLoading)
        load.cancel()
        await load.value

        let retryRepository = makeRepository(protocolClass: FailingHomeFeedProtocol.self)
        var readAgain = false
        await model.bootstrap(repository: retryRepository) {
            readAgain = true
            return cached
        }
        XCTAssertTrue(readAgain)
        XCTAssertEqual(model.videos.map(\.bvid), ["cached"])
        XCTAssertFalse(model.isLoading)
    }

    @MainActor
    func testLateHomeSnapshotDoesNotAppearInNewCategory() async {
        let model = HomeViewModel()
        let repository = makeRepository(protocolClass: FailingHomeFeedProtocol.self)
        let (snapshots, reader) = AsyncStream<[BiliVideo]>.makeStream()
        let snapshotRequested = expectation(description: "Snapshot read started")
        let load = Task {
            await model.bootstrap(repository: repository) {
                snapshotRequested.fulfill()
                return await snapshots.first { @Sendable _ in true }
            }
        }
        let outcome = await XCTWaiter.fulfillment(of: [snapshotRequested], timeout: 5)
        XCTAssertEqual(outcome, .completed)

        model.category = .popular
        await model.load(repository: repository)
        reader.yield([BiliVideo.testStub(bvid: "cached")])
        reader.finish()
        await load.value
        XCTAssertTrue(model.videos.isEmpty)
        XCTAssertNotNil(model.errorMessage)
    }

    private func makeRepository(protocolClass: URLProtocol.Type) -> PaladalaRepository {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [protocolClass]
        return PaladalaRepository(apiClient: BilibiliAPIClient(session: URLSession(configuration: configuration)))
    }
}

private class PendingHomeFeedProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private final class FailingHomeFeedProtocol: PendingHomeFeedProtocol, @unchecked Sendable {
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
}

final class PlayerDanmakuWindowTests: XCTestCase {
    func testKeepsTheThreeNewestEntriesAndIncludesBothWindowBoundaries() {
        let items = makeItems(at: [0, 0.5, 1, 1, 1, 1, 4, 7, 10])

        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 0).map(\.id), [0])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 1).map(\.id), [3, 4, 5])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 7).map(\.id), [6, 7])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 11.5).map(\.id), [7, 8])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 11.501).map(\.id), [8])
    }

    func testSeeksAndChangingTheCommentListUseTheCurrentInputs() {
        let items = makeItems(at: [0, 5, 10])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 10).map(\.id), [2])
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: items, at: 5).map(\.id), [1])
        XCTAssertTrue(PlayerDanmakuWindow.visibleItems(in: [], at: 5).isEmpty)
        XCTAssertEqual(PlayerDanmakuWindow.visibleItems(in: makeItems(at: [4]), at: 5).map(\.time), [4])
        XCTAssertTrue(PlayerDanmakuWindow.visibleItems(in: items, at: 15).isEmpty)

        for time in [-1, Double.nan, .infinity] {
            XCTAssertTrue(PlayerDanmakuWindow.visibleItems(in: items, at: time).isEmpty)
        }
    }

    private func makeItems(at times: [Double]) -> [BiliDanmakuItem] {
        times.enumerated().map { index, time in
            BiliDanmakuItem(id: index, time: time, mode: 1, fontSize: 25, color: 0xffffff, text: "Item \(index)")
        }
    }
}

// MARK: - Test stub

private extension BiliVideo {
    /// Minimal `BiliVideo` for cache tests — only `bvid` is checked by
    /// the assertions, so the rest stay at zero. Kept private to the
    /// test target so it cannot leak into production code.
    static func testStub(bvid: String) -> BiliVideo {
        BiliVideo(
            bvid: bvid,
            aid: 0,
            cid: 0,
            title: "",
            ownerName: "",
            coverURL: nil,
            duration: 0,
            viewCount: 0,
            danmakuCount: 0,
            likeCount: 0,
            description: "",
            ownerMid: 0,
            resumeTime: nil
        )
    }
}
