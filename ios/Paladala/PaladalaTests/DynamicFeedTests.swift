import Foundation
import XCTest
@testable import Paladala

@MainActor
final class DynamicFeedTests: XCTestCase {
    func testDynamicFeedDecodesOpusAndDrawPictures() async throws {
        let page = try await makeClient().dynamicFeed()
        let opus = try XCTUnwrap(page.items.first { $0.id == "opus" })
        let draw = try XCTUnwrap(page.items.first { $0.id == "draw" })
        let title = try XCTUnwrap(page.items.first { $0.id == "title" })

        XCTAssertEqual(page.nextOffset, "next-page")
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(page.items.contains { $0.id == "hidden" })
        XCTAssertEqual(opus.authorMid, 5_000_000_001)
        XCTAssertEqual(opus.text, "今日 & 明日")
        XCTAssertEqual(opus.imageURLs.map(\.absoluteString), [
            "https://images.example.invalid/opus-1.jpg",
            "https://images.example.invalid/opus-2.jpg"
        ])
        XCTAssertEqual(draw.authorMid, 42)
        XCTAssertEqual(draw.text, "Legacy summary")
        XCTAssertEqual(draw.imageURLs.map(\.absoluteString), ["https://images.example.invalid/draw.jpg"])
        XCTAssertNil(title.authorMid)
        XCTAssertEqual(title.text, "Title fallback")
        XCTAssertTrue(title.imageURLs.isEmpty)
    }

    func testDynamicArchiveDecodesOwnerAndDuration() async throws {
        let page = try await makeClient().dynamicFeed()
        let short = try XCTUnwrap(page.items.first { $0.id == "short" }?.attachedVideo)
        let feature = try XCTUnwrap(page.items.first { $0.id == "feature" }?.attachedVideo)
        let numeric = try XCTUnwrap(page.items.first { $0.id == "numeric" }?.attachedVideo)
        let malformed = try XCTUnwrap(page.items.first { $0.id == "malformed" }?.attachedVideo)

        XCTAssertEqual(short.ownerMid, 42)
        XCTAssertEqual(short.duration, 185)
        XCTAssertEqual(feature.ownerMid, 5_000_000_007)
        XCTAssertEqual(feature.duration, 3_723)
        XCTAssertEqual(numeric.ownerMid, 9)
        XCTAssertEqual(numeric.duration, 11)
        XCTAssertEqual(malformed.ownerMid, 0)
        XCTAssertEqual(malformed.duration, 0)
    }

    func testAttentionFeedStillKeepsFollowedAndUnknownAuthors() async throws {
        let client = makeClient()
        client.cookieProvider = { "SESSDATA=fixture" }

        let page = try await client.attentionFeed(followingFilter: [42])

        XCTAssertEqual(page.items.map(\.id), ["draw", "title", "short", "numeric", "malformed"])
        XCTAssertFalse(page.needsLogin)
    }

    func testVideoCaptionHidesOnlyTheRepeatedTitle() async throws {
        let page = try await makeClient().dynamicFeed()
        let video = try XCTUnwrap(page.items.first { $0.id == "short" }?.attachedVideo)
        func post(_ text: String) -> DynamicPost {
            DynamicPost(id: "12345", author: "Creator", authorAvatarURL: nil,
                        text: text, timeLabel: "剛剛", attachedVideo: video)
        }

        XCTAssertTrue(post(" \(video.title)\n").caption.isEmpty)
        XCTAssertEqual(post("  幕後花絮\n第二天  ").caption, "幕後花絮\n第二天")
        XCTAssertEqual(post("").originalURL?.absoluteString, "https://t.bilibili.com/12345")
        XCTAssertNil(makePost(UUID().uuidString).originalURL)
    }

    func testLoginRequiredIsDistinctFromTransportFailure() async {
        let client = makeClient()
        let model = DynamicFeedViewModel { _ in
            try await client.dynamicFeed(offset: "login-required")
        }
        await model.refresh()
        XCTAssertEqual(model.phase, .needsLogin)
        XCTAssertTrue(model.posts.isEmpty)
        XCTAssertFalse(model.hasMore)
    }

    func testRefreshFailureKeepsPostsAndCursor() async {
        let original = makePost("original")
        var offsets: [String] = []
        let model = DynamicFeedViewModel { offset in
            offsets.append(offset)
            if offsets.count == 2 { throw URLError(.networkConnectionLost) }
            return DynamicFeedPage(items: [original], nextOffset: "next", hasMore: true)
        }

        await model.refresh()
        await model.refresh()

        XCTAssertEqual(offsets, ["", ""])
        XCTAssertEqual(model.posts, [original])
        XCTAssertEqual(model.phase, .refreshFailed)
        XCTAssertTrue(model.hasMore)
    }

    func testPaginationRetriesDeduplicatesPostsAndStopsAtRepeatedCursor() async {
        let original = makePost("original")
        let added = makePost("added")
        let nextPage = DynamicFeedPage(items: [
            makePost("original", author: "Cross-page duplicate"),
            added,
            makePost("added", author: "Same-page duplicate")
        ], nextOffset: "next", hasMore: true)
        var offsets: [String] = []
        let model = DynamicFeedViewModel { offset in
            offsets.append(offset)
            if offset.isEmpty {
                return DynamicFeedPage(items: [original], nextOffset: "next", hasMore: true)
            }
            if offsets.count == 2 { throw URLError(.networkConnectionLost) }
            return nextPage
        }

        await model.refresh()
        await model.loadMore()

        XCTAssertEqual(model.posts, [original])
        XCTAssertEqual(model.phase, .paginationFailed)
        XCTAssertTrue(model.hasMore)

        await model.loadMore()
        await model.loadMore()

        XCTAssertEqual(offsets, ["", "next", "next"])
        XCTAssertEqual(model.posts, [original, added])
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.hasMore)
    }

    func testInFlightPaginationCannotAppendAfterRefresh() async {
        let original = makePost("original")
        let refreshed = makePost("refreshed")
        let stalePage = DynamicFeedPage(items: [makePost("stale")], nextOffset: "stale-next", hasMore: true)
        let started = XCTestExpectation(description: "Pagination suspended in fetch")
        var pendingPage: CheckedContinuation<DynamicFeedPage, Never>?
        var refreshCount = 0
        let model = DynamicFeedViewModel { offset in
            try Task.checkCancellation()
            if offset == "next" {
                return await withCheckedContinuation { continuation in
                    pendingPage = continuation
                    started.fulfill()
                }
            }
            refreshCount += 1
            return refreshCount == 1
                ? DynamicFeedPage(items: [original], nextOffset: "next", hasMore: true)
                : DynamicFeedPage(items: [refreshed], nextOffset: "", hasMore: false)
        }

        await model.refresh()
        let pagination = Task { await model.loadMore() }
        defer {
            pagination.cancel()
            pendingPage?.resume(returning: stalePage)
        }
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(result, .completed)
        guard let continuation = pendingPage else { return }
        XCTAssertEqual(model.phase, .loadingMore)

        await model.refresh()
        pendingPage = nil
        continuation.resume(returning: stalePage)
        await pagination.value

        XCTAssertEqual(model.posts, [refreshed])
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.hasMore)
    }

    func testRecentAuthorsKeepsFirstKnownAuthorInFeedOrderAndCapsAtTwelve() {
        let posts = [
            makePost("unknown"),
            makePost("first", mid: 82),
            makePost("unknown-again"),
            makePost("older-duplicate", author: "Renamed", mid: 82),
            makePost("second", mid: 6),
            makePost("invalid", mid: 0)
        ] + (10...22).map { makePost("author-\($0)", mid: Int64($0)) }

        let authors = DynamicPost.recentAuthors(in: posts)

        XCTAssertEqual(authors.map(\.id), ["first", "second"] + (10...19).map { "author-\($0)" })
    }

    private func makePost(_ id: String, author: String = "Creator", mid: Int64? = nil) -> DynamicPost {
        DynamicPost(
            id: id,
            author: author,
            authorAvatarURL: nil,
            text: "",
            timeLabel: "剛剛",
            attachedVideo: nil,
            authorMid: mid
        )
    }

    private func makeClient() -> BilibiliAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DynamicFeedFixtureProtocol.self]
        return BilibiliAPIClient(session: URLSession(configuration: configuration))
    }
}

private final class DynamicFeedFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              url.path == "/x/polymer/web-dynamic/v1/feed/all",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let needsLogin = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains { $0.name == "offset" && $0.value == "login-required" } == true
        client?.urlProtocol(self, didLoad: needsLogin ? Data(#"{"code":-101}"#.utf8) : Self.payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static let payload = Data(#"""
    {
      "code": 0,
      "data": {
        "offset": "next-page",
        "has_more": true,
        "items": [
          {
            "id_str": "opus",
            "modules": {
              "module_author": {"name": "Creator", "mid": "5000000001"},
              "module_dynamic": {"major": {"opus": {
                "summary": {"text": "今日 &amp; <em>明日</em>"},
                "pics": [
                  null,
                  {"url": "//images.example.invalid/opus-1.jpg"},
                  "unexpected element",
                  {"url": {}},
                  {"url": "file:///opus.jpg"},
                  {"url": "relative.jpg"},
                  {"url": "http://images.example.invalid/opus-2.jpg"}
                ]
              }}}
            }
          },
          {
            "id_str": "draw",
            "modules": {
              "module_author": {"mid": 42},
              "module_dynamic": {"major": {
                "opus": {"summary": "Legacy summary", "pics": false},
                "draw": {"items": [{"src": "https://images.example.invalid/draw.jpg"}, {}]}
              }}
            }
          },
          {
            "id_str": "title",
            "modules": {
              "module_author": {"mid": "unknown"},
              "module_dynamic": {"major": {"opus": {"title": "Title fallback"}}}
            }
          },
          {
            "id_str": "short",
            "modules": {
              "module_author": {"mid": 42},
              "module_dynamic": {"major": {"archive": {"aid": 1, "duration_text": "03:05"}}}
            }
          },
          {
            "id_str": "feature",
            "modules": {
              "module_author": {"mid": 21},
              "module_dynamic": {"major": {"archive": {
                "aid": 2, "owner": {"mid": "5000000007"}, "duration_text": "1:02:03"
              }}}
            }
          },
          {
            "id_str": "numeric",
            "modules": {"module_dynamic": {"major": {"archive": {
              "aid": 3, "owner_mid": 9, "duration": 11, "duration_text": "0:22"
            }}}}
          },
          {
            "id_str": "malformed",
            "modules": {"module_dynamic": {"major": {"archive": {
              "aid": 4, "duration": "3::05", "duration_text": "9223372036854775807:00:00"
            }}}}
          },
          {"id_str": "hidden", "visible": false}
        ]
      }
    }
    """#.utf8)
}
