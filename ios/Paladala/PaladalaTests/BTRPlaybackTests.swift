import AVFoundation
import AVKit
import UIKit
import Foundation
import Network
import Synchronization
import XCTest
@testable import Paladala

final class BTRPlaybackTests: XCTestCase {
    private static let fragmentRange = 1_537..<2_401_660
    private static let startupBytes = 64 * 1024

    func testDefaultAccelerationReassemblesTheSegment() async throws {
        let fragment = Self.fragmentRange
        let requests = RequestLog()
        let fixture = try await makeFixture(primaryDelay: { range in
            let delay = range.lowerBound == fragment.lowerBound ? 0.6 : 0.2
            requests.record(range, responseDelay: delay)
            return delay
        })
        defer { fixture.stop() }

        XCTAssertNil(fixture.defaults.object(forKey: "paladala.btrEnabled"))
        XCTAssertNil(fixture.defaults.object(forKey: "paladala.btrThreads"))
        try await assertCompleteSegment(fixture)

        let result = requests.drain()
        XCTAssertGreaterThan(result.peakPending, 1)
        assertSplitRanges(result.ranges)
    }

    func testLiveSettingsSelectSingleStreamOrApplyManualParallelism() async throws {
        let requests = RequestLog()
        let fixture = try await makeFixture(primaryDelay: { range in
            requests.record(range, responseDelay: 0.4)
            return 0.4
        })
        defer { fixture.stop() }

        fixture.defaults.set(1, forKey: "paladala.btrThreads")
        try await assertCompleteSegment(fixture)
        XCTAssertEqual(requests.drain().ranges, [Self.fragmentRange])

        fixture.defaults.set(2, forKey: "paladala.btrThreads")
        fixture.defaults.set(false, forKey: "paladala.btrEnabled")
        try await assertCompleteSegment(fixture)
        XCTAssertEqual(requests.drain().ranges, [Self.fragmentRange])

        fixture.defaults.set(true, forKey: "paladala.btrEnabled")
        try await assertCompleteSegment(fixture)
        let result = requests.drain()
        XCTAssertEqual(result.peakPending, 2)
        assertSplitRanges(result.ranges)
    }

    func testSlowStartupRangeCanCompleteFromAnotherMirror() async throws {
        let start = Self.fragmentRange.lowerBound
        let startupRange = start..<(start + Self.startupBytes)
        let mirrors = Mutex(Set<Int>())
        let delay: @Sendable (Range<Int>, Int) -> TimeInterval = { range, mirror in
            guard range == startupRange else { return 0 }
            return mirrors.withLock { requestedMirrors in
                requestedMirrors.insert(mirror)
                return requestedMirrors.count == 1 ? 3 : 0
            }
        }
        let fixture = try await makeFixture(
            primaryDelay: { delay($0, 0) },
            backupDelay: { delay($0, 1) }
        )
        defer { fixture.stop() }
        fixture.defaults.set(2, forKey: "paladala.btrThreads")

        try await assertCompleteSegment(fixture)
        XCTAssertEqual(mirrors.withLock { $0 }, [0, 1])
    }

    func testRejectedChunkFallsBackOnceWithoutCommittingPartialResponse() async throws {
        let log = RequestLog()
        let range = Self.fragmentRange
        let fixture = try await makeFixture(primaryDelay: { _ in 0 }, reject: { request, _ in
            log.record(request, responseDelay: 0)
            return request != range
        })
        defer { fixture.stop() }
        try await assertCompleteSegment(fixture)
        let first = log.drain().ranges
        XCTAssertTrue(first.contains { $0 != range })
        XCTAssertEqual(first.filter { $0 == range }.count, 1)

        try await assertCompleteSegment(fixture)
        XCTAssertEqual(log.drain().ranges, [range])
    }

    func testIgnoredRangeIsCancelledWithoutWaitingForVideoBody() async throws {
        // Simulate a CDN ignoring Range, advertising 1 GB and then stalling.
        // Send a small initial buffer so URLSession can finish MIME detection.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        defer { server.cancel() }
        let queue = DispatchQueue(label: "BTRIgnoredRange")
        server.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: 1000000000\r\n\r\n"
                let bytes = Data(headers.utf8) + Data(count: 1024)
                connection.send(content: bytes, completion: .contentProcessed { _ in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                        connection.cancel()
                    }
                })
            }
        }
        server.start(queue: queue)
        for _ in 0..<100 {
            if server.state == .ready, let port = server.port, port.rawValue > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try XCTUnwrap(server.port.flatMap { $0.rawValue > 0 ? $0.rawValue : nil })
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/video.m4s"))
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.setValue("bytes=512-65535", forHTTPHeaderField: "Range")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await BTRRangeTransfer.fetch(request, range: 512..<65536, fileSize: 1_000_000_000, session: session)
            XCTFail("Accepted HTTP 200 for a partial range")
        } catch {
            XCTAssertEqual(String(describing: error), "unexpected HTTP status 200")
        }
    }

    func testWrongSizeMirrorIsNeverSplicedIntoVideo() async throws {
        let log = RequestLog()
        let fixture = try await makeFixture(
            primaryDelay: { _ in 0.03 },
            backupDelay: { range in
                log.record(range, responseDelay: 0)
                return 0
            },
            wrongSizeBackup: true
        )
        defer { fixture.stop() }
        try await assertCompleteSegment(fixture)
        XCTAssertFalse(log.drain().ranges.isEmpty)
        XCTAssertEqual(fixture.proxy.byteCount, Int64(Self.fragmentRange.count))
    }

    func testCacheDoesNotMixCodecsOrSizesAtTheSameQuality() async throws {
        let bvid = "BV" + UUID().uuidString
        let logs = RequestLog()
        let fixture = try await makeFixture(
            primaryDelay: { range in
                logs.record(range, responseDelay: 0)
                return 0
            },
            bvid: bvid, codec: "hvc1.1.6.L93.B0"
        )
        defer { fixture.stop() }
        let base = PlaybackPrefetchManager.shared.cacheDirectory
        func file(_ codecs: String?) throws -> URL {
            let key = PlaybackPrefetchManager.cacheKey(bvid: bvid, qn: 32, cid: 1, codecs: codecs)
            let dir = base.appendingPathComponent(key, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("video.m4s")
        }
        let files = try [file(nil), file("avc1.640033"), file("hvc1.1.6.l93.b0")]
        defer {
            for url in files { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
        let size = Self.fragmentRange.upperBound + 37
        try Data(repeating: 1, count: size).write(to: files[0])
        try Data(repeating: 2, count: size).write(to: files[1])
        try await assertCompleteSegment(fixture)
        XCTAssertFalse(logs.drain().ranges.isEmpty)

        try Data(repeating: 3, count: size + 1).write(to: files[2])
        try await assertCompleteSegment(fixture)
        XCTAssertFalse(logs.drain().ranges.isEmpty)

        var cached = Data(count: size)
        cached.replaceSubrange(Self.fragmentRange, with: fixture.expectedBody)
        try cached.write(to: files[2])
        try await assertCompleteSegment(fixture)
        XCTAssertTrue(logs.drain().ranges.isEmpty)
    }

    func testAutoAndSingleStreamOnRateLimitedFixture() async throws {
        // Simulate an independent 2 MB/s cap on each Range request. This
        // models one specific CDN bottleneck, not a general speed guarantee.
        let fixture = try await makeFixture(primaryDelay: { range in
            0.02 + Double(range.count) / 2_000_000
        })
        defer { fixture.stop() }
        for enabled in [false, true] {
            fixture.defaults.set(enabled, forKey: BTRSettings.enabledKey)
            let start = ContinuousClock.now
            try await assertCompleteSegment(fixture)
            print("BTR fixture enabled=\(enabled) bytes=\(Self.fragmentRange.count) elapsed=\(start.duration(to: .now))")
        }
    }

    @MainActor
    func testAVPlayerUsesBTRForManualModeAndAfterDirectRejection() async throws {
        // Grow the first mdat with unused padding. The original H.264 samples
        // and their offsets within each moof stay unchanged. Update the first
        // SIDX reference as well so AVPlayer requests a splittable fragment.
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        var video = try Data(contentsOf: url)
        let padding = 600 * 1024
        let firstMoof = 865
        let firstMdat = 1065
        let secondMoof = 18_060
        XCTAssertEqual(video[firstMdat + 4 ..< firstMdat + 8], Data("mdat".utf8))
        func patchSize(at offset: Int, size: Int) {
            withUnsafeBytes(of: UInt32(size).bigEndian) { video.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        patchSize(at: 817, size: secondMoof - firstMoof + padding)
        patchSize(at: firstMdat, size: secondMoof - firstMdat + padding)
        video.insert(contentsOf: Data(count: padding), at: secondMoof)

        // A video-only asset needs a real rendering surface to advance.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let surface = AVPlayerViewController()
        window.rootViewController = surface
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        for manual in [false, true] {
            let suite = "BTRPlayer.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            if manual { defaults.set(2, forKey: BTRSettings.threadsKey) }
            let proxy = LocalHLSProxyServer(btrDefaults: defaults)
            defer { proxy.stop() }
            let sawDirect = Mutex(false)
            let sawSplit = Mutex(false)
            let server = try RangeFixtureServer(data: video, responseDelay: { _ in 0 }) { range, _ in
                if proxy.safeBaseURL == nil && !manual {
                    // Permit direct SIDX preparation, reject the following
                    // native media fetch to exercise automatic handover.
                    if range.lowerBound == 0 && range.count > 865 && range.count < 128 * 1024 {
                        return false
                    }
                    sawDirect.withLock { $0 = true }
                    return true
                }
                if range.lowerBound == firstMoof && range.count == Self.startupBytes {
                    sawSplit.withLock { $0 = true }
                }
                return false
            }
            defer { server.stop() }
            let upstream = try await Self.upstreamURL(server)
            let player = PlayerController(playback: RangeFixtureServer.playback(url: upstream), proxyServer: proxy)
            player.player.isMuted = true
            surface.player = player.player
            defer {
                surface.player = nil
                player.tearDown()
            }
            XCTAssertEqual(player.usesProxy, manual)
            let deadline = ContinuousClock.now + .seconds(10)
            while !(surface.isReadyForDisplay && player.player.currentTime().seconds > 0.1),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTAssertTrue(player.usesProxy)
            XCTAssertEqual(sawDirect.withLock { $0 }, !manual)
            XCTAssertTrue(sawSplit.withLock { $0 })
            XCTAssertNil(player.playerError)
            XCTAssertTrue(surface.isReadyForDisplay)
            XCTAssertGreaterThan(player.player.currentTime().seconds, 0.1)
        }
    }

    private func assertCompleteSegment(
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let request = URLRequest(
            url: fixture.segmentURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15
        )
        let (body, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse, file: file, line: line)
        XCTAssertEqual(http.statusCode, 200, file: file, line: line)
        XCTAssertEqual(http.expectedContentLength, Int64(Self.fragmentRange.count), file: file, line: line)
        XCTAssertNil(http.value(forHTTPHeaderField: "Content-Range"), file: file, line: line)
        XCTAssertEqual(body, fixture.expectedBody, file: file, line: line)
    }

    private func assertSplitRanges(
        _ ranges: [Range<Int>],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ordered = ranges.sorted { $0.lowerBound < $1.lowerBound }
        XCTAssertGreaterThan(ordered.count, 1, file: file, line: line)
        XCTAssertEqual(ordered.first?.count, Self.startupBytes, file: file, line: line)
        var cursor = Self.fragmentRange.lowerBound
        for range in ordered {
            XCTAssertEqual(range.lowerBound, cursor, file: file, line: line)
            cursor = range.upperBound
        }
        XCTAssertEqual(cursor, Self.fragmentRange.upperBound, file: file, line: line)
    }

    private func makeFixture(
        primaryDelay: @escaping @Sendable (Range<Int>) -> TimeInterval,
        backupDelay: (@Sendable (Range<Int>) -> TimeInterval)? = nil,
        wrongSizeBackup: Bool = false,
        bvid: String? = nil,
        codec: String = "avc1.4D400A",
        reject: @escaping @Sendable (Range<Int>, String) -> Bool = { _, _ in false }
    ) async throws -> Fixture {
        let fragment = Self.fragmentRange
        var bytes = Data(count: fragment.upperBound + 37)
        bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for offset in buffer.indices {
                buffer[offset] = UInt8(truncatingIfNeeded: offset ^ (offset >> 8) ^ (offset >> 16))
            }
        }

        let suite = "BTRPlaybackTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let proxy = LocalHLSProxyServer(port: 0, btrDefaults: defaults)
        let primary = try RangeFixtureServer(data: bytes, responseDelay: primaryDelay, shouldReject: reject)
        var backup: RangeFixtureServer?
        do {
            if let backupDelay {
                let alternate = wrongSizeBackup ? Data(repeating: 0xee, count: bytes.count + 45) : bytes
                backup = try RangeFixtureServer(data: alternate, responseDelay: backupDelay)
            }
            let primaryURL = try await Self.upstreamURL(primary)
            var backups: [URL] = []
            if let backup { backups.append(try await Self.upstreamURL(backup)) }
            let start = Int64(fragment.lowerBound)
            let track = BiliDashSource.Track(
                baseURL: primaryURL, backupURLs: backups, codecs: codec,
                bandwidth: 8_000_000, mimeType: "video/mp4",
                initializationRange: .init(offset: 0, length: 1_024),
                indexRange: nil, mediaStartOffset: start, totalDuration: 2,
                width: 1280, height: 720, qualityId: 32
            )
            let playback = BiliPlayback(
                dash: BiliDashSource(video: track, audio: nil), fallbackURL: nil,
                referer: URL(string: "https://www.bilibili.com/")!
            )
            let index = TrackSegmentIndex(
                initializationRange: 0..<1_024,
                fragments: [MediaFragment(
                    byteRange: start..<Int64(fragment.upperBound), startTime: 0,
                    duration: 2, startsWithSAP: true, startPrefixHex: nil
                )],
                timescale: 1, firstMediaOffset: start, sidxRange: nil, totalDuration: 2,
                upstreamFileSize: Int64(bytes.count)
            )
            _ = try await proxy.servePrepared(
                .init(video: .init(index: index, upstreamIndex: 0), audio: nil),
                playback: playback, bvid: bvid, cid: bvid == nil ? nil : 1
            )
            let baseURL = try XCTUnwrap(proxy.safeBaseURL)
            let playlistURL = baseURL.appendingPathComponent("video.m3u8")
            let (playlist, response) = try await URLSession.shared.data(from: playlistURL)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let segment = try XCTUnwrap(String(decoding: playlist, as: UTF8.self)
                .split(separator: "\n").first { $0.contains("/segment?") })
            let segmentURL = try XCTUnwrap(URL(string: String(segment), relativeTo: playlistURL))
            return Fixture(
                proxy: proxy, upstreams: [primary, backup].compactMap { $0 },
                defaults: defaults, suite: suite, segmentURL: segmentURL,
                expectedBody: bytes.subdata(in: fragment)
            )
        } catch {
            proxy.stop()
            primary.stop()
            backup?.stop()
            defaults.removePersistentDomain(forName: suite)
            throw error
        }
    }

    private static func upstreamURL(_ server: RangeFixtureServer) async throws -> URL {
        for _ in 0..<100 {
            if let port = server.port {
                return try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/video.m4s"))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.cannotConnectToHost)
    }

    private struct Fixture {
        let proxy: LocalHLSProxyServer
        let upstreams: [RangeFixtureServer]
        let defaults: UserDefaults
        let suite: String
        let segmentURL: URL
        let expectedBody: Data

        func stop() {
            proxy.stop()
            for upstream in upstreams { upstream.stop() }
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private final class RequestLog: Sendable {
        private struct State {
            var ranges: [Range<Int>] = []
            var pendingUntil: [ContinuousClock.Instant] = []
            var peakPending = 0
        }

        private let state = Mutex(State())

        func record(_ range: Range<Int>, responseDelay: TimeInterval) {
            let now = ContinuousClock.now
            state.withLock { state in
                state.ranges.append(range)
                // A response cannot finish before the fixture's send delay elapses.
                state.pendingUntil.removeAll { $0 <= now }
                state.pendingUntil.append(now + .seconds(responseDelay))
                state.peakPending = max(state.peakPending, state.pendingUntil.count)
            }
        }

        func drain() -> (ranges: [Range<Int>], peakPending: Int) {
            state.withLock { state in
                let result = (state.ranges, state.peakPending)
                state = State()
                return result
            }
        }
    }
}
