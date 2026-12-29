import Foundation
import Synchronization
import XCTest
@testable import Paladala

@MainActor
final class DASHPreparationTests: XCTestCase {
    func testDirectPreparationFetchesOneRangePerTrackAndRestartsAfterProxyStop() async throws {
        let videoRequests = Mutex<[Range<Int>]>([])
        let audioRequests = Mutex<[Range<Int>]>([])
        let video = try RangeFixtureServer(data: fixture("video")) { range in
            videoRequests.withLock { $0.append(range) }
            return 0
        }
        defer { video.stop() }
        let audio = try RangeFixtureServer(data: fixture("audio")) { range in
            audioRequests.withLock { $0.append(range) }
            return 0
        }
        defer { audio.stop() }
        let videoURL = try await url(for: video)
        let audioURL = try await url(for: audio)
        let playback = RangeFixtureServer.playback(url: videoURL, audioURL: audioURL)
        let proxy = LocalHLSProxyServer(port: 0)
        proxy.stop()
        defer { proxy.stop() }
        let generation = proxy.currentPrepGenerationValue()

        let prepared = try await proxy.prepareDirectPlayback(playback)

        XCTAssertEqual(prepared.video.index.fragments.count, 4)
        XCTAssertEqual(prepared.audio?.index.fragments.count, 1)
        XCTAssertEqual(prepared.video.index.firstMediaOffset, 865)
        XCTAssertEqual(prepared.audio?.index.firstMediaOffset, 785)
        XCTAssertEqual(videoRequests.withLock { $0 }, [0..<(865 + 4_096)])
        XCTAssertEqual(audioRequests.withLock { $0 }, [0..<(785 + 4_096)])
        XCTAssertNil(proxy.currentPlaylistURL)
        XCTAssertFalse(proxy.isManifestReady)
        XCTAssertEqual(proxy.currentPrepGenerationValue(), generation)
    }

    func testDirectPreparationUsesHealthyBackupAndLoopbackReusesItsIndex() async throws {
        let data = try fixture("video")
        var corrupt = data
        corrupt.replaceSubrange(869..<873, with: "mdat".utf8)
        let primary = try RangeFixtureServer(data: corrupt)
        defer { primary.stop() }
        let backupRequests = Mutex<[Range<Int>]>([])
        let backup = try RangeFixtureServer(data: data) { range in
            backupRequests.withLock { $0.append(range) }
            return 0
        }
        defer { backup.stop() }
        let primaryURL = try await url(for: primary)
        let backupURL = try await url(for: backup)
        let playback = RangeFixtureServer.playback(url: primaryURL, backups: [backupURL])
        let proxy = LocalHLSProxyServer(port: 0)
        defer { proxy.stop() }

        let prepared = try await proxy.prepareDirectPlayback(playback)
        XCTAssertEqual(prepared.video.upstreamIndex, 1)
        let playlist = try await proxy.servePrepared(prepared, playback: playback)
        let (body, response) = try await URLSession.shared.data(from: playlist)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("#EXT-X-STREAM-INF"))
        let track = try XCTUnwrap(playback.dash?.video)
        XCTAssertEqual(proxy.activeUpstreamForTest(for: track), backupURL)
        XCTAssertEqual(backupRequests.withLock { $0.count }, 1)

        let generation = proxy.currentPrepGenerationValue()
        _ = try await proxy.prepareDirectPlayback(RangeFixtureServer.playback(url: backupURL))
        XCTAssertEqual(proxy.currentPrepGenerationValue(), generation)
        XCTAssertEqual(proxy.currentPlaylistURL, playlist)
        XCTAssertTrue(proxy.isManifestReady)
        XCTAssertEqual(proxy.activeUpstreamForTest(for: track), backupURL)
    }

    func testDirectRangeAcceptsKnownFileLengthAndEOFClamping() throws {
        let partial = try LocalHLSProxyServer.validatedDirectRange(
            response(contentRange: "bytes 12-19/100", contentLength: "8"), requested: 12..<20
        )
        XCTAssertEqual(partial.range, 12..<20)
        XCTAssertEqual(partial.fileSize, 100)

        let shortFile = try LocalHLSProxyServer.validatedDirectRange(
            response(contentRange: "bytes 0-19/20", contentLength: "20"), requested: 0..<100
        )
        XCTAssertEqual(shortFile.range, 0..<20)
        XCTAssertEqual(shortFile.fileSize, 20)
    }

    func testDirectRangeRejectsIgnoredShiftedAndMalformedRanges() throws {
        let invalid = try [
            response(status: 200, contentRange: "bytes 0-19/100"),
            response(contentRange: nil),
            response(contentRange: "bytes 1-19/100"),
            response(contentRange: "bytes 0-18/100"),
            response(contentRange: "bytes 0-19/*"),
            response(contentRange: "bytes 0-19/18"),
            response(contentRange: "bytes 0-19/100", contentLength: "19"),
            response(contentRange: "bytes 0-19/100", contentEncoding: "gzip"),
        ]
        for response in invalid {
            XCTAssertThrowsError(try LocalHLSProxyServer.validatedDirectRange(response, requested: 0..<20))
        }
    }

    private func response(
        status: Int = 206,
        contentRange: String?,
        contentLength: String? = nil,
        contentEncoding: String? = nil
    ) throws -> HTTPURLResponse {
        var headers: [String: String] = [:]
        headers["Content-Range"] = contentRange
        headers["Content-Length"] = contentLength
        headers["Content-Encoding"] = contentEncoding
        return try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://fixture.invalid")!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: headers
        ))
    }

    private func fixture(_ kind: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-\(kind)", withExtension: "m4s"))
        return try Data(contentsOf: url)
    }

    private func url(for fixture: RangeFixtureServer) async throws -> URL {
        let deadline = ContinuousClock.now + .seconds(2)
        while fixture.port == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let port = try XCTUnwrap(fixture.port)
        return URL(string: "http://127.0.0.1:\(port)/fixture.m4s")!
    }
}
