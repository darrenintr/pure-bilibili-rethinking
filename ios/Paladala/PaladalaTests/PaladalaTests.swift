import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Paladala

final class PaladalaTests: XCTestCase {
    @MainActor
    func test_playProgressRejectsEmptyBvid() {
        var snapshots: [[PlayProgressEntry]] = []
        let store = makeStore { snapshots.append($0) }

        store.update(bvid: "", currentTime: 1, duration: 100)

        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(snapshots.isEmpty)
    }

    @MainActor
    func test_playProgressPersistsAtMostOncePerFiveSeconds() {
        let clock = TestClock()
        var snapshots: [[PlayProgressEntry]] = []
        let store = makeStore(clock: clock) { snapshots.append($0) }

        store.update(bvid: "BV1", currentTime: 0, duration: 100)
        for tick in 1...9 {
            clock.advance(by: 0.5)
            store.update(
                bvid: "BV1",
                currentTime: Double(tick) * 0.5,
                duration: 100
            )
        }

        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(store.entries["BV1"]?.currentTime, 0)
        XCTAssertEqual(store.lastProgress(for: "BV1")?.currentTime, 4.5)

        clock.advance(by: 0.5)
        store.update(bvid: "BV1", currentTime: 5, duration: 100)

        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(store.entries["BV1"]?.currentTime, 5)
    }

    @MainActor
    func test_playProgressForceFlushPersistsLatestPendingSample() {
        let clock = TestClock()
        var snapshots: [[PlayProgressEntry]] = []
        let store = makeStore(clock: clock) { snapshots.append($0) }

        store.update(bvid: "BV1", currentTime: 0, duration: 100)
        clock.advance(by: 1)
        store.update(bvid: "BV1", currentTime: 42, duration: 100)
        XCTAssertEqual(snapshots.count, 1)

        store.flushPending()

        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(store.entries["BV1"]?.currentTime, 42)
    }

    @MainActor
    func test_playProgressForceUpdateBypassesCadence() {
        let clock = TestClock()
        var snapshots: [[PlayProgressEntry]] = []
        let store = makeStore(clock: clock) { snapshots.append($0) }

        store.update(bvid: "BV1", currentTime: 0, duration: 100)
        clock.advance(by: 1)
        store.update(
            bvid: "BV1",
            currentTime: 40,
            duration: 100,
            force: true
        )

        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(store.entries["BV1"]?.currentTime, 40)
    }

    func test_musicVideosUsesNewlistEndpoint() async throws {
        let session = makeStubSession { request in
            Self.emptyVideoListResponse(for: request)
        }
        defer { session.invalidateAndCancel() }

        let videos = try await BilibiliAPIClient(session: session).musicVideos(page: 2)

        XCTAssertTrue(videos.isEmpty)
        XCTAssertEqual(StubURLProtocol.metrics.lastPath, "/x/web-interface/newlist")
    }

    func testPrewarmAndConcurrentFeedRequestsShareOneNavigationFetch() async throws {
        let session = makeStubSession(delay: 0.1) { request in
            if request.url?.path == "/x/web-interface/nav" {
                return Self.playbackNavResponse(for: request)
            }
            return Self.emptyVideoListResponse(for: request)
        }
        defer { session.invalidateAndCancel() }
        let client = BilibiliAPIClient(session: session)

        async let prewarm: Void = client.prewarmWbiKeys()
        async let first = client.recommendedVideos()
        async let second = client.recommendedVideos(freshIndex: 1)
        _ = try await (prewarm, first, second)
        XCTAssertEqual(StubURLProtocol.metrics.started, 3)
        await client.prewarmWbiKeys()
        XCTAssertEqual(StubURLProtocol.metrics.started, 3)

        await client.invalidateWBISigner()
        await client.prewarmWbiKeys()
        XCTAssertEqual(StubURLProtocol.metrics.started, 4)
    }

    func testCancelledFeedDoesNotCancelSharedPrewarm() async throws {
        let session = makeStubSession(delay: 0.2) { request in
            XCTAssertEqual(request.url?.path, "/x/web-interface/nav")
            return Self.playbackNavResponse(for: request)
        }
        defer { session.invalidateAndCancel() }
        let client = BilibiliAPIClient(session: session)
        let prewarm = Task { await client.prewarmWbiKeys() }
        for _ in 0..<100 where StubURLProtocol.metrics.started == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let feed = Task { try await client.recommendedVideos() }
        try await Task.sleep(for: .milliseconds(20))
        feed.cancel()
        do {
            _ = try await feed.value
            XCTFail("Cancelled feed should stop before making a recommendation request")
        } catch is CancellationError {}
        await prewarm.value
        await client.prewarmWbiKeys()
        XCTAssertEqual(StubURLProtocol.metrics.started, 1)
        // URLProtocol.stopLoading can also be called after a successful delivery.
        // A completed response and no second fetch prove prewarm filled the cache.
        XCTAssertEqual(StubURLProtocol.metrics.finished, 1)
    }

    func testFailedPrewarmCanRetry() async throws {
        let session = makeStubSession { request in
            if StubURLProtocol.metrics.started == 1 { throw URLError(.timedOut) }
            return Self.playbackNavResponse(for: request)
        }
        defer { session.invalidateAndCancel() }
        let client = BilibiliAPIClient(session: session)
        await client.prewarmWbiKeys()
        await client.prewarmWbiKeys()
        await client.prewarmWbiKeys()
        XCTAssertEqual(StubURLProtocol.metrics.started, 2)
    }

    func testSignedFeedRetriesRejectedEnvelopeEvenWhenPayloadHasWrongType() async throws {
        let session = makeStubSession { request in
            if request.url?.path == "/x/web-interface/nav" {
                return Self.playbackNavResponse(for: request)
            }
            let (response, _) = Self.response(statusCode: 200, for: request)
            if StubURLProtocol.metrics.started == 2 {
                return (response, Data(#"{"code":-403,"data":"rejected"}"#.utf8))
            }
            return (response, Data(#"{"code":0,"data":{"item":[{"bvid":"BVRetry","title":"Retry","aid":1,"cid":2}]}}"#.utf8))
        }
        defer { session.invalidateAndCancel() }
        let videos = try await BilibiliAPIClient(session: session).recommendedVideos()
        XCTAssertEqual(videos.map(\.bvid), ["BVRetry"])
        XCTAssertEqual(StubURLProtocol.metrics.started, 4)
    }

    func testEpisodeResolvesNestedPlaybackFromOneRequest() async throws {
        let session = makeStubSession { request in
            XCTAssertEqual(request.url?.path, "/pgc/player/web/v2/playurl")
            let (response, _) = Self.response(statusCode: 200, for: request)
            let body = #"{"code":0,"result":{"video_info":{"hls_url":"https://example.com/episode.m3u8","accept_quality":[80,64],"quality":80}}}"#
            return (response, Data(body.utf8))
        }
        defer { session.invalidateAndCancel() }
        let playback = try await BilibiliAPIClient(session: session).pgcPlayurl(epId: 42, seasonId: 9)
        XCTAssertEqual(playback.fallbackURL?.lastPathComponent, "episode.m3u8")
        XCTAssertEqual(playback.referer.absoluteString, "https://www.bilibili.com/bangumi/play/ss9")
        XCTAssertEqual(playback.acceptQuality, [80, 64])
        XCTAssertEqual(StubURLProtocol.metrics.started, 1)
    }

    func testEpisodeErrorsPreserveAvailabilityAndMissingData() async throws {
        let session = makeStubSession { request in
            let (response, _) = Self.response(statusCode: 200, for: request)
            let body = StubURLProtocol.metrics.started == 1
                ? #"{"code":-10403,"message":"unavailable"}"#
                : #"{"code":0,"result":{}}"#
            return (response, Data(body.utf8))
        }
        defer { session.invalidateAndCancel() }
        let client = BilibiliAPIClient(session: session)
        do {
            _ = try await client.pgcPlayurl(epId: 1)
            XCTFail("Expected an availability error")
        } catch BilibiliAPIError.api(let message) {
            XCTAssertEqual(message, "unavailable")
        }
        do {
            _ = try await client.pgcPlayurl(epId: 2)
            XCTFail("Expected a missing payload error")
        } catch BilibiliAPIError.missingData {}
        XCTAssertEqual(StubURLProtocol.metrics.started, 2)
    }

    func test_playbackTransportTimeoutDoesNotTryLowerQualities() async throws {
        let session = makeStubSession { request in
            if request.url?.path == "/x/web-interface/nav" {
                return Self.playbackNavResponse(for: request)
            }
            XCTAssertEqual(Self.playbackQuality(in: request), "80")
            throw URLError(.timedOut)
        }
        defer { session.invalidateAndCancel() }

        do {
            _ = try await BilibiliAPIClient(session: session).playbackURL(bvid: "BVfixture", cid: 1)
            XCTFail("Expected the transport timeout to propagate")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(StubURLProtocol.metrics.lastPath, "/x/player/wbi/playurl")
    }

    func test_playbackQualityGateStillTriesTheNextQuality() async throws {
        let session = makeStubSession { request in
            if request.url?.path == "/x/web-interface/nav" {
                return Self.playbackNavResponse(for: request)
            }
            let (response, _) = Self.response(statusCode: 200, for: request)
            switch Self.playbackQuality(in: request) {
            case "80":
                return (response, Data(#"{"code":-62004,"message":"VIP required"}"#.utf8))
            case "64":
                return (response, Data(#"{"code":0,"data":{"h5_url":"https://example.com/video.m3u8"}}"#.utf8))
            default:
                XCTFail("Unexpected playback quality")
                return Self.response(statusCode: 404, for: request)
            }
        }
        defer { session.invalidateAndCancel() }

        let playback = try await BilibiliAPIClient(session: session).playbackURL(bvid: "BVfixture", cid: 1)
        XCTAssertEqual(playback.fallbackURL?.absoluteString, "https://example.com/video.m3u8")
    }

    func test_playbackSelectsEquivalentHEVCForAffectedAVC() async throws {
        let dash = try await dashPlayback()
        XCTAssertEqual(dash.video.codecs, "hvc1.1.6.L120.90")
        XCTAssertEqual(dash.video.qualityId, 32)
        XCTAssertEqual(dash.video.width, 852)
        XCTAssertEqual(dash.video.height, 480)
        XCTAssertEqual(dash.video.baseURL.lastPathComponent, "hevc.m4s")
        XCTAssertEqual(dash.video.backupURLs.first?.host, "backup.example.com")
        XCTAssertEqual(dash.video.indexRange?.offset, 1083)
        XCTAssertEqual(dash.video.initializationRange.length, 3559)
        XCTAssertEqual(dash.video.mediaStartOffset, 3559)
        XCTAssertEqual(dash.audio?.codecs, "mp4a.40.2")
        XCTAssertEqual(dash.audio?.baseURL.lastPathComponent, "audio.m4s")
        let lowAudio = try await dashPlayback(audioQuality: 30216)
        XCTAssertEqual(lowAudio.video.codecs, "hvc1.1.6.L120.90")
        XCTAssertEqual(lowAudio.audio?.qualityId, 30216)
    }

    func test_playbackKeepsOrdinaryAVCAndHighResolutionAVC() async throws {
        let ordinary = try await dashPlayback(avc: "avc1.64001F")
        XCTAssertEqual(ordinary.video.codecs, "avc1.64001F")
        XCTAssertEqual(ordinary.video.mediaStartOffset, 3393)
        let hd = try await dashPlayback(height: 720, hevcHeight: 720)
        XCTAssertEqual(hd.video.codecs, "avc1.640033")
    }

    func test_playbackDoesNotSwapToAnIncompatibleHEVCTrack() async throws {
        let otherQuality = try await dashPlayback(hevcQuality: 16)
        let otherSize = try await dashPlayback(hevcHeight: 360)
        let main10 = try await dashPlayback(hevc: "hvc1.2.4.L120.90")
        let missingIndex = try await dashPlayback(hevcIndex: "")
        let overlappingIndex = try await dashPlayback(hevcIndex: "917-3392")
        for dash in [otherQuality, otherSize, main10, missingIndex, overlappingIndex] {
            XCTAssertEqual(dash.video.codecs, "avc1.640033")
            XCTAssertEqual(dash.video.baseURL.lastPathComponent, "avc.m4s")
            XCTAssertEqual(dash.video.mediaStartOffset, 3393)
        }
    }

    private func dashPlayback(
        avc: String = "avc1.640033", height: Int = 480,
        hevc: String = "hvc1.1.6.L120.90", hevcQuality: Int = 32,
        hevcHeight: Int = 480, hevcIndex: String = "1083-3558", audioQuality: Int = 30280
    ) async throws -> BiliDashSource {
        let body = """
        {"code":0,"data":{"dash":{"duration":12000,"video":[
          {"id":32,"width":852,"height":\(height),"codecs":"\(avc)",
           "baseUrl":"https://example.com/avc.m4s",
           "SegmentBase":{"Initialization":"0-916","indexRange":"917-3392"}},
          {"id":\(hevcQuality),"width":852,"height":\(hevcHeight),"codecs":"\(hevc)",
           "baseUrl":"https://example.com/hevc.m4s","backupUrl":["https://backup.example.com/hevc.m4s"],
           "SegmentBase":{"Initialization":"0-1082","indexRange":"\(hevcIndex)"}}
        ],"audio":[
          {"id":30216,"bandwidth":64000,"codecs":"mp4a.40.2","baseUrl":"https://example.com/low.m4s",
           "SegmentBase":{"Initialization":"0-601","indexRange":"602-851"}},
          {"id":30280,"bandwidth":192000,"codecs":"mp4a.40.2","baseUrl":"https://example.com/audio.m4s",
           "SegmentBase":{"Initialization":"0-600","indexRange":"601-850"}}
        ]}}}
        """
        let session = makeStubSession { request in
            if request.url?.path == "/x/web-interface/nav" {
                return Self.playbackNavResponse(for: request)
            }
            let (response, _) = Self.response(statusCode: 200, for: request)
            return (response, Data(body.utf8))
        }
        defer { session.invalidateAndCancel() }
        let source = try await BilibiliAPIClient(session: session).playbackURL(
            bvid: "BVfixture", cid: 1, preferredAudioQuality: audioQuality
        )
        return try XCTUnwrap(source.dash)
    }

    @MainActor
    func test_searchShowsVideosWhileUserSearchIsPendingAndCancelsTheOldQuery() async throws {
        let oldUsersStarted = DispatchSemaphore(value: 0)
        let releaseOldUsers = DispatchSemaphore(value: 0)
        let session = makeStubSession { request in
            let body: String
            if request.url?.path == "/x/web-interface/nav" {
                body = #"{"data":{"wbi_img":{"img_url":"https://example.com/fixture-img.png","sub_url":"https://example.com/fixture-sub.png"}}}"#
            } else {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                let keyword = query?.first { $0.name == "keyword" }?.value
                let type = query?.first { $0.name == "search_type" }?.value
                switch (keyword, type) {
                case ("first", "bili_user"):
                    oldUsersStarted.signal()
                    _ = releaseOldUsers.wait(timeout: .now() + 10)
                    body = #"{"code":0,"data":{"result":[{"mid":101,"uname":"First user"}]}}"#
                case ("first", "video"):
                    body = #"{"code":0,"data":{"result":[{"bvid":"BVFirst","title":"First video"}]}}"#
                case ("second", "bili_user"):
                    body = #"{"code":0,"data":{"result":[{"mid":102,"uname":"Second user"}]}}"#
                case ("second", "video"):
                    body = #"{"code":0,"data":{"result":[{"bvid":"BVSecond","title":"Second video"}]}}"#
                default:
                    XCTFail("Unexpected search request \(request.url?.absoluteString ?? "")")
                    return Self.response(statusCode: 404, for: request)
                }
            }
            let (response, _) = Self.response(statusCode: 200, for: request)
            return (response, Data(body.utf8))
        }
        defer {
            releaseOldUsers.signal()
            session.invalidateAndCancel()
        }

        let repository = PaladalaRepository(apiClient: BilibiliAPIClient(session: session))
        let model = HomeViewModel()
        let first = try XCTUnwrap(model.submitSearch(" first ", repository: repository))
        await waitForSearchState {
            !model.videos.isEmpty && oldUsersStarted.wait(timeout: .now()) == .success
        }
        XCTAssertEqual(model.videos.map(\.title), ["First video"])
        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.isLoadingSearchUsers)

        let second = try XCTUnwrap(model.submitSearch("second", repository: repository))
        await second.value
        await first.value
        await waitForSearchState { StubURLProtocol.metrics.cancelled > 0 }
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(model.submittedSearchQuery, "second")
        XCTAssertEqual(model.videos.map(\.title), ["Second video"])
        XCTAssertEqual(model.searchUsers.map(\.mid), [102])
        XCTAssertFalse(model.isLoadingSearchUsers)
    }

    @MainActor
    func test_searchSuggestionsCancelThePreviousEditAndDeduplicateDisplayNames() async {
        let oldSuggestionStarted = DispatchSemaphore(value: 0)
        let releaseOldSuggestion = DispatchSemaphore(value: 0)
        let session = makeStubSession { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let term = query?.first { $0.name == "term" }?.value
            let body: String
            switch term {
            case "first":
                oldSuggestionStarted.signal()
                _ = releaseOldSuggestion.wait(timeout: .now() + 10)
                body = #"{"result":{"tag":[{"name":"old suggestion"}]}}"#
            case "second":
                body = #"{"result":{"tag":[{"name":"<em>second</em>"},{"name":"second"}]}}"#
            default:
                XCTFail("Unexpected suggestion request \(request.url?.absoluteString ?? "")")
                return Self.response(statusCode: 404, for: request)
            }
            let (response, _) = Self.response(statusCode: 200, for: request)
            return (response, Data(body.utf8))
        }
        defer {
            releaseOldSuggestion.signal()
            session.invalidateAndCancel()
        }

        let repository = PaladalaRepository(apiClient: BilibiliAPIClient(session: session))
        let model = HomeViewModel()
        model.updateSearchQuery("first", repository: repository)
        await waitForSearchState { oldSuggestionStarted.wait(timeout: .now()) == .success }

        model.updateSearchQuery("second", repository: repository)
        await waitForSearchState {
            model.searchSuggestions == ["second"] && StubURLProtocol.metrics.cancelled > 0
        }
        model.updateSearchQuery(" ", repository: repository)
        XCTAssertTrue(model.searchSuggestions.isEmpty)
    }

    @MainActor
    private func waitForSearchState(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for search state")
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func test_rateLimitBackoffStopsWhenRequestTaskIsCancelled() async {
        let session = makeStubSession { request in
            Self.response(statusCode: 429, for: request)
        }
        defer { session.invalidateAndCancel() }

        let client = BilibiliAPIClient(session: session)
        let requestTask = Task {
            try await client.musicVideos(page: 1)
        }

        for _ in 0..<100 where StubURLProtocol.metrics.finished == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(StubURLProtocol.metrics.finished, 1)

        // The first 429 response has completed and the client is now in
        // its 1.2-second backoff. Cancellation must stop before a second
        // URLSession request is created.
        requestTask.cancel()
        do {
            _ = try await requestTask.value
            XCTFail("A cancelled backoff must not complete successfully")
        } catch is CancellationError {
            // Expected when cancellation interrupts Task.sleep(for:).
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }

        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(StubURLProtocol.metrics.started, 1)
    }

    @MainActor
    func test_requestProvidersExecuteOnMainActor() async throws {
        let session = makeStubSession { request in
            if request.url?.path == "/x/v2/feed/index" {
                return Self.emptyAppFeedResponse(for: request)
            }
            return Self.emptyVideoListResponse(for: request)
        }
        defer { session.invalidateAndCancel() }

        let client = BilibiliAPIClient(session: session)
        let probe = AuthProviderProbe()
        client.cookieProvider = { probe.cookieHeader() }
        client.appConfigProvider = { probe.appConfig() }

        _ = try await client.musicVideos(page: 1)
        _ = try await client.appRecommendedVideos()

        XCTAssertGreaterThanOrEqual(probe.cookieCalls, 2)
        XCTAssertEqual(probe.appConfigCalls, 1)
        XCTAssertTrue(probe.allCallsWereOnMainThread)
    }

    @MainActor
    func test_postSnapshotsCookieAndCSRFBeforeAccountCanChange() async throws {
        let session = makeStubSession { request in
            Self.emptySuccessResponse(for: request)
        }
        defer { session.invalidateAndCancel() }

        let client = BilibiliAPIClient(session: session)
        let provider = RotatingCookieProvider()
        client.cookieProvider = { provider.nextCookie() }

        try await client.addCoins(aid: 1)

        let metrics = StubURLProtocol.metrics
        XCTAssertEqual(provider.callCount, 1)
        XCTAssertEqual(metrics.lastCookie, "bili_jct=token=value; SESSDATA=account-a")
        XCTAssertTrue(metrics.lastBody?.contains("csrf=token%3Dvalue") == true)
    }

    func test_videoActionsUseTheWebEndpointsAndActiveAccount() async throws {
        let session = makeStubSession { request in
            if request.url?.path == "/x/web-interface/archive/relation" {
                XCTAssertEqual(request.httpMethod, "GET")
                let url = try XCTUnwrap(request.url)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query?.first { $0.name == "bvid" }?.value, "BV1fixture")
                let (response, _) = Self.response(statusCode: 200, for: request)
                return (response, Data(#"{"code":0,"data":{"like":true}}"#.utf8))
            }
            XCTAssertEqual(request.httpMethod, "POST")
            return Self.emptySuccessResponse(for: request)
        }
        defer { session.invalidateAndCancel() }

        let client = BilibiliAPIClient(session: session)
        let cookie = "SESSDATA=fixture; bili_jct=test=csrf; buvid3=fixture"
        client.cookieProvider = { cookie }
        let repository = PaladalaRepository(apiClient: client)
        let video = BiliVideo(
            bvid: "BV1fixture", aid: 42, cid: 1, title: "Fixture", ownerName: "",
            coverURL: nil, duration: 0, viewCount: 0, danmakuCount: 0,
            likeCount: 0, description: "", ownerMid: 0
        )

        let liked = try await repository.isVideoLiked(video: video)
        XCTAssertTrue(liked)
        XCTAssertEqual(StubURLProtocol.metrics.lastCookie, cookie)

        try await repository.likeVideo(video: video, action: 2)
        XCTAssertEqual(StubURLProtocol.metrics.lastPath, "/x/web-interface/archive/like")
        XCTAssertEqual(StubURLProtocol.metrics.lastBody, "aid=42&csrf=test%3Dcsrf&like=2")

        try await repository.addToFavorites(video: video, folderID: 5_000_000_001)
        XCTAssertEqual(StubURLProtocol.metrics.lastPath, "/x/v3/fav/resource/deal")
        XCTAssertEqual(StubURLProtocol.metrics.lastCookie, cookie)
        XCTAssertEqual(
            StubURLProtocol.metrics.lastBody,
            "add_media_ids=5000000001&csrf=test%3Dcsrf&rid=42&type=2"
        )
        XCTAssertEqual(StubURLProtocol.metrics.started, 3)
    }

    func test_sessionExpiryCallbackIsLatchedAndDeliveredOnMainActor() async {
        let session = makeStubSession { request in
            Self.response(statusCode: 401, for: request)
        }
        defer { session.invalidateAndCancel() }

        let client = BilibiliAPIClient(session: session)
        let probe = AuthFailureProbe()
        client.onAuthFailure = {
            probe.recordCallback(isMainThread: Thread.isMainThread)
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    _ = try? await client.musicVideos(page: 1)
                }
            }
        }

        for _ in 0..<100 where probe.callCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(probe.callCount, 1)
        XCTAssertTrue(probe.allCallbacksWereOnMainThread)

        client.resetAuthFailureLatch()
        _ = try? await client.musicVideos(page: 1)
        for _ in 0..<100 where probe.callCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(probe.callCount, 2)
    }

    func test_appErrorDescriptorIgnoresCancellation() {
        XCTAssertNil(AppErrorDescriptor.describe(CancellationError()))
        XCTAssertNil(AppErrorDescriptor.describe(URLError(.cancelled)))
    }

    func test_appErrorDescriptorMapsNetworkAndAuthenticationErrors() throws {
        let network = try XCTUnwrap(
            AppErrorDescriptor.describe(URLError(.notConnectedToInternet))
        )
        XCTAssertEqual(network.kind, .network)
        XCTAssertTrue(network.isRetryable)
        XCTAssertEqual(network.message, "當前沒有網路連線，請聯網後重試。")

        let authentication = try XCTUnwrap(
            AppErrorDescriptor.describe(BilibiliAPIError.sessionExpired)
        )
        XCTAssertEqual(authentication.kind, .authentication)
        XCTAssertFalse(authentication.isRetryable)
    }

    @MainActor
    func test_appErrorCenterDeduplicatesAndAdvancesQueuedErrors() {
        var now = Date(timeIntervalSince1970: 1_000)
        let center = AppErrorCenter(
            deduplicationInterval: 10,
            now: { now }
        )

        center.present(URLError(.timedOut), context: "home.refresh")
        let firstID = center.current?.id
        center.present(URLError(.timedOut), context: "home.refresh")
        center.present(URLError(.notConnectedToInternet), context: "music.refresh")

        XCTAssertEqual(center.current?.id, firstID)
        center.dismiss()
        XCTAssertEqual(center.current?.descriptor.kind, .network)
        XCTAssertEqual(center.current?.context, "music.refresh")

        now.addTimeInterval(11)
        center.dismiss()
        center.present(URLError(.timedOut), context: "home.refresh")
        XCTAssertNotNil(center.current)
    }

    @MainActor
    func test_appErrorCenterRunsRecoveryAfterDismissingAlert() {
        let center = AppErrorCenter()
        var recovered = false
        center.present(
            URLError(.timedOut),
            context: "video.load",
            recoveryLabel: "重試",
            recovery: { recovered = true }
        )

        center.recover()

        XCTAssertTrue(recovered)
        XCTAssertNil(center.current)
    }

    @MainActor
    func test_loadStateCancellationPreservesExistingValueAndHasNoError() async {
        let state = LoadState(value: [1, 2, 3])

        await state.load({ throw CancellationError() }, errorText: "不應顯示")

        XCTAssertEqual(state.value, [1, 2, 3])
        XCTAssertNil(state.errorMessage)
        XCTAssertFalse(state.isLoading)
    }

    func test_lyricTrackFindsLastLineAtOrBeforePlaybackTime() {
        let track = BiliLyricTrack(
            lines: [
                BiliLyricLine(startTime: 2, text: "First", isMetadata: false, ordinal: 0),
                BiliLyricLine(startTime: 8, text: "Second", isMetadata: false, ordinal: 1),
                BiliLyricLine(startTime: 15, text: "Third", isMetadata: false, ordinal: 2),
            ],
            language: "zh-CN"
        )

        XCTAssertEqual(track.index(at: 0), 0)
        XCTAssertEqual(track.index(at: 2), 0)
        XCTAssertEqual(track.index(at: 14.999), 1)
        XCTAssertEqual(track.index(at: 15), 2)
        XCTAssertEqual(track.index(at: 999), 2)
        XCTAssertEqual(track.index(at: .nan), 0)
    }

    func test_lyricParserPreservesSourceOrderForEqualTimestamps() throws {
        let raw = #"{"body":[{"from":10,"to":11,"content":"First ten"},{"from":5,"to":6,"content":"Five"},{"from":10,"to":12,"content":"Second ten"}]}"#
        let track = try XCTUnwrap(BiliLyricParser.parse(text: raw, language: "en"))

        XCTAssertEqual(track.lines.map(\.text), ["Five", "First ten", "Second ten"])
        XCTAssertEqual(track.lines.map(\.ordinal), [1, 0, 2])
        XCTAssertEqual(track.index(at: 10), 2)
    }

    private func makeStubSession(
        delay: TimeInterval = 0,
        handler: @escaping StubURLProtocol.Handler
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.configure(delay: delay, handler: handler)
        return URLSession(configuration: configuration)
    }

    private static func emptyAppFeedResponse(
        for request: URLRequest
    ) -> (HTTPURLResponse, Data) {
        let (response, _) = response(statusCode: 200, for: request)
        return (response, Data(#"{"code":0,"message":"OK","data":{"items":[]}}"#.utf8))
    }

    private static func playbackNavResponse(for request: URLRequest) -> (HTTPURLResponse, Data) {
        let (response, _) = response(statusCode: 200, for: request)
        let body = #"{"data":{"wbi_img":{"img_url":"https://example.com/fixture-img.png","sub_url":"https://example.com/fixture-sub.png"}}}"#
        return (response, Data(body.utf8))
    }

    private static func playbackQuality(in request: URLRequest) -> String? {
        guard let url = request.url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "qn" })?.value
    }

    private static func emptySuccessResponse(
        for request: URLRequest
    ) -> (HTTPURLResponse, Data) {
        let (response, _) = response(statusCode: 200, for: request)
        return (response, Data(#"{"code":0,"message":"OK","data":{}}"#.utf8))
    }

    private static func emptyVideoListResponse(
        for request: URLRequest
    ) -> (HTTPURLResponse, Data) {
        let (response, _) = response(statusCode: 200, for: request)
        let body = Data(#"{"code":0,"message":"OK","data":{"archives":[]}}"#.utf8)
        return (response, body)
    }

    private static func response(
        statusCode: Int,
        for request: URLRequest
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (response, Data())
    }

    @MainActor
    private func makeStore(
        clock: TestClock = TestClock(),
        persistenceObserver: @escaping @MainActor ([PlayProgressEntry]) -> Void
    ) -> PlayProgressStore {
        PlayProgressStore(
            initialEntries: [:],
            nowProvider: { clock.now },
            persistenceObserver: persistenceObserver,
            schedulesDelayedFlushes: false,
            observesLifecycle: false
        )
    }
}

@MainActor
private final class TestClock {
    private(set) var now = Date(timeIntervalSince1970: 1_000)

    func advance(by interval: TimeInterval) {
        now = now.addingTimeInterval(interval)
    }
}


@MainActor
private final class AuthProviderProbe {
    private(set) var cookieCalls = 0
    private(set) var appConfigCalls = 0
    private(set) var allCallsWereOnMainThread = true

    func cookieHeader() -> String? {
        cookieCalls += 1
        allCallsWereOnMainThread = allCallsWereOnMainThread && Thread.isMainThread
        return nil
    }

    func appConfig() -> BiliAppConfig? {
        appConfigCalls += 1
        allCallsWereOnMainThread = allCallsWereOnMainThread && Thread.isMainThread
        return BiliAppConfig(buvid3: nil, mid: 0, csrf: nil, accessKey: nil)
    }
}

@MainActor
private final class RotatingCookieProvider {
    private(set) var callCount = 0

    func nextCookie() -> String? {
        callCount += 1
        if callCount == 1 {
            return "bili_jct=token=value; SESSDATA=account-a"
        }
        return "bili_jct=other; SESSDATA=account-b"
    }
}

private final class AuthFailureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var callbacksStayedOnMainThread = true

    var callCount: Int {
        lock.withLock { callbacks }
    }

    var allCallbacksWereOnMainThread: Bool {
        lock.withLock { callbacksStayedOnMainThread }
    }

    func recordCallback(isMainThread: Bool) {
        lock.withLock {
            callbacks += 1
            callbacksStayedOnMainThread = callbacksStayedOnMainThread && isMainThread
        }
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private struct State {
        var delay: TimeInterval = 0
        var handler: Handler?
        var lastPath: String?
        var lastCookie: String?
        var lastBody: String?
        var started = 0
        var finished = 0
        var cancelled = 0
    }

    nonisolated(unsafe) private static var state = State()
    private static let lock = NSLock()
    private var workItem: DispatchWorkItem?

    static var metrics: (
        lastPath: String?,
        lastCookie: String?,
        lastBody: String?,
        started: Int,
        finished: Int,
        cancelled: Int
    ) {
        lock.withLock {
            (
                lastPath: state.lastPath,
                lastCookie: state.lastCookie,
                lastBody: state.lastBody,
                started: state.started,
                finished: state.finished,
                cancelled: state.cancelled
            )
        }
    }

    static func configure(delay: TimeInterval, handler: @escaping Handler) {
        lock.withLock {
            state = State(delay: delay, handler: handler)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let configuration = Self.lock.withLock {
            Self.state.lastPath = request.url?.path
            Self.state.lastCookie = request.value(forHTTPHeaderField: "Cookie")
            Self.state.lastBody = Self.bodyString(of: request)
            Self.state.started += 1
            return (Self.state.delay, Self.state.handler)
        }
        guard let handler = configuration.1 else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let urlProtocol = self
        let item = DispatchWorkItem {
            let result = Result { try handler(urlProtocol.request) }
            let isCancelled = Self.lock.withLock { urlProtocol.workItem?.isCancelled == true }
            if isCancelled { return }
            Self.lock.withLock { Self.state.finished += 1 }
            switch result {
            case .success(let (response, data)):
                urlProtocol.client?.urlProtocol(urlProtocol, didReceive: response, cacheStoragePolicy: .notAllowed)
                urlProtocol.client?.urlProtocol(urlProtocol, didLoad: data)
                urlProtocol.client?.urlProtocolDidFinishLoading(urlProtocol)
            case .failure(let error):
                urlProtocol.client?.urlProtocol(urlProtocol, didFailWithError: error)
            }
        }
        workItem = item
        DispatchQueue.global().asyncAfter(deadline: .now() + configuration.0, execute: item)
    }

    override func stopLoading() {
        guard let workItem, !workItem.isCancelled else { return }
        workItem.cancel()
        Self.lock.withLock { Self.state.cancelled += 1 }
    }

    /// URLSession hands the request body to the protocol as
    /// `httpBodyStream` on newer SDKs (`httpBody` is nil), so read
    /// whichever one is populated.
    private static func bodyString(of request: URLRequest) -> String? {
        if let data = request.httpBody {
            return String(data: data, encoding: .utf8)
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: 4096)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(data: data, encoding: .utf8)
    }
}

final class DanmakuProtobufDecoderTests: XCTestCase {
    func testDecodesSlicedDataWithUnicodeAndKeepsWireOrderAndFallbackIDs() throws {
        let text = " \u{FEFF}彈幕👋\n"
        let textWithBOM = lengthDelimited(7, [0xef, 0xbb, 0xbf] + Array(text.utf8))
        let invalidUTF8 = lengthDelimited(7, [0xf0, 0x28, 0x8c, 0xbc])
        let skippedFixed64: [UInt8] = [0x49] + Array(repeating: 0xff, count: 8)
        let firstFields: [UInt8] = [0x10, 100, 0x18, 1, 0x20, 25, 0x28, 0xac, 0x02]
        let first = lengthDelimited(1, firstFields + textWithBOM + invalidUTF8 + skippedFixed64)
        let blank = lengthDelimited(1, lengthDelimited(7, Array("\t　\n".utf8)))
        let invalid = lengthDelimited(1, invalidUTF8)
        let earlier = lengthDelimited(1, [0x08, 7, 0x10, 5] + lengthDelimited(7, Array("早".utf8)))
        let tied = lengthDelimited(1, [0x10, 5] + lengthDelimited(7, Array("同時".utf8)))
        let skippedFixed32: [UInt8] = [0x1d, 1, 2, 3, 4]
        let skippedLength = lengthDelimited(4, [0xff])
        let payload = Data([0xff] + first + blank + invalid + earlier + skippedFixed32 + skippedLength + tied)

        let decoded = try BiliDanmakuProtobufDecoder.parse(payload.dropFirst())

        XCTAssertEqual(decoded.map(\.text), [text, "早", "同時"])
        XCTAssertEqual(decoded.map(\.id), [0, 7, 2])
        XCTAssertEqual(decoded.map(\.time), [0.1, 0.005, 0.005])
        XCTAssertEqual(decoded.first?.mode, 1)
        XCTAssertEqual(decoded.first?.fontSize, 25)
        XCTAssertEqual(decoded.first?.color, 300)
    }

    func testRejectsMalformedWireDataAndKeepsChildReadsWithinTheirBounds() throws {
        XCTAssertTrue(try BiliDanmakuProtobufDecoder.parse(Data()).isEmpty)
        let validItem = lengthDelimited(1, lengthDelimited(7, [0x61]))
        let malformed: [[UInt8]] = [
            [0],
            [0x0a, 5, 0x3a, 1, 0x61],
            lengthDelimited(1, [0x3a, 1]) + validItem,
            lengthDelimited(1, [0x10, 0x80]) + validItem,
            [0x11, 0, 0, 0],
            [0x13],
            Array(repeating: 0xff, count: 9) + [0x02]
        ]

        for fixture in malformed {
            XCTAssertThrowsError(try BiliDanmakuProtobufDecoder.parse(Data(validItem + fixture)), "\(fixture)")
        }
    }

    private func lengthDelimited(_ field: UInt8, _ bytes: [UInt8]) -> [UInt8] {
        [field << 3 | 2, UInt8(bytes.count)] + bytes
    }
}

@MainActor
final class DownloadBackgroundGraceTests: XCTestCase {
    @Published private var states: [String: VideoDownloadState] = [:]

    func testLastTransferEndsGraceEvenIfFailedRowsRemain() {
        states = ["video": .downloading(progress: 0), "audio": .downloading(progress: 0)]
        var ended: [UIBackgroundTaskIdentifier] = []
        let token = UIBackgroundTaskIdentifier(rawValue: 41)
        let grace = DownloadBackgroundGrace(states: $states, begin: { _ in token }, end: { ended.append($0) })
        states["video"] = .failed(message: "Offline")
        states["audio"] = .downloading(progress: 0.75)
        XCTAssertTrue(ended.isEmpty)
        states["audio"] = nil
        XCTAssertEqual(ended, [token])
        grace.finish()
        XCTAssertEqual(ended, [token])
    }

    func testExpiredGraceCannotEndTheNextBackgroundGrant() {
        states = ["video": .downloading(progress: 0)]
        var expire: (@MainActor @Sendable () -> Void)?
        var ended: [UIBackgroundTaskIdentifier] = []
        let first = UIBackgroundTaskIdentifier(rawValue: 41)
        let second = UIBackgroundTaskIdentifier(rawValue: 42)
        let old = DownloadBackgroundGrace(
            states: $states, begin: { expire = $0; return first }, end: { ended.append($0) }
        )
        expire?()
        let current = DownloadBackgroundGrace(
            states: $states, begin: { _ in second }, end: { ended.append($0) }
        )
        old.finish()
        expire?()
        XCTAssertEqual(ended, [first])
        current.finish()
        states.removeAll()
        XCTAssertEqual(ended, [first, second])
    }
}
