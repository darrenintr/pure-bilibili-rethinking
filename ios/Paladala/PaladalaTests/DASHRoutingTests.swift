import AVFoundation
import AVKit
import Foundation
import Synchronization
import UIKit
import XCTest
@testable import Paladala

@MainActor
final class DASHRoutingTests: XCTestCase {
    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for DASH playback", file: file, line: line)
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private func videoData() throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        return try Data(contentsOf: url)
    }

    private func withPlayback(
        _ server: RangeFixtureServer,
        proxy: LocalHLSProxyServer,
        mode: PlayerController.DASHMode = .automatic,
        audioURL: URL? = nil,
        verify: (PlayerController, AVPlayerViewController) async throws -> Void
    ) async throws {
        defer { proxy.stop(); server.stop() }
        try await waitFor { server.port != nil }
        let port = try XCTUnwrap(server.port)
        let url = URL(string: "http://127.0.0.1:\(port)/\(UUID())/video.m4s?signature=a%2Fb")!
        let source = RangeFixtureServer.playback(url: url, audioURL: audioURL)
        let controller = PlayerController(playback: source, proxyServer: proxy, dashMode: mode)
        controller.player.isMuted = true
        defer { controller.tearDown() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let surface = AVPlayerViewController()
        surface.player = controller.player
        window.rootViewController = surface
        window.makeKeyAndVisible()
        defer {
            surface.player = nil
            window.isHidden = true
            previousWindow?.makeKey()
        }
        try await verify(controller, surface)
    }

    func testFiveTimesAndBackKeepsPlayingOnBothDASHRoutes() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-audio", withExtension: "m4s"))
        let audio = try RangeFixtureServer(data: Data(contentsOf: fixture))
        defer { audio.stop() }
        try await waitFor { audio.port != nil }
        let port = try XCTUnwrap(audio.port)
        for mode in [PlayerController.DASHMode.automatic, .proxyOnly] {
            let url = URL(string: "http://127.0.0.1:\(port)/\(UUID())/audio.m4s")!
            let upstream = try RangeFixtureServer(data: videoData())
            let proxy = try RangeFixtureServer.automaticProxy()
            try await withPlayback(upstream, proxy: proxy, mode: mode, audioURL: url) { controller, surface in
                let player = controller.player
                try await waitFor { surface.isReadyForDisplay && player.currentTime().seconds > 0.05 }
                let item = try XCTUnwrap(player.currentItem)
                XCTAssertEqual(controller.usesProxy, mode == .proxyOnly)
                XCTAssertTrue(item.canPlayFastForward)
                controller.setRate(5)
                // A 5x readback alone can mask a false end at the first fragment boundary.
                try await waitFor { player.currentTime().seconds > 1.3 }
                XCTAssertEqual(player.rate, 5)
                controller.setRate(1)
                let position = player.currentTime().seconds
                try await waitFor { player.currentTime().seconds > position + 0.3 }
                XCTAssertEqual(player.rate, 1)
                XCTAssertTrue(player.currentItem === item)
                XCTAssertFalse(item.errorLog()?.events.contains { $0.errorStatusCode == -12318 } ?? false)
                XCTAssertNil(controller.playerError)
            }
        }
    }

    func testSavedFastRateWaitsForReadinessAndRespectsPause() async throws {
        let upstream = try RangeFixtureServer(data: videoData())
        try await withPlayback(upstream, proxy: RangeFixtureServer.automaticProxy()) { controller, _ in
            controller.setRate(5)
            controller.pause()
            let player = controller.player
            try await waitFor { player.currentItem?.status == .readyToPlay }
            XCTAssertEqual(player.rate, 0)
            controller.play()
            try await waitFor { player.currentTime().seconds > 1.2 }
            XCTAssertEqual(player.rate, 5)
            try await waitFor {
                player.currentTime().seconds >= 3.9 && player.timeControlStatus == .paused &&
                    !controller.fastForwardUnavailable
            }
            // The last keyframe can precede the end. Allow one refill for
            // the tail and verify that replay still uses the chosen speed.
            XCTAssertLessThanOrEqual(controller.seekGeneration, 1)
            controller.play()
            try await waitFor { player.currentTime().seconds < 2 && player.rate == 5 }
            XCTAssertNil(controller.playerError)
        }
    }

    func testSavedFastRateStartsAfterDeferredSeek() async throws {
        let upstream = try RangeFixtureServer(data: videoData())
        try await withPlayback(upstream, proxy: RangeFixtureServer.automaticProxy()) { controller, _ in
            controller.setRate(5)
            controller.seek(to: 0.5)
            try await waitFor { !controller.isSeeking && controller.player.currentTime().seconds > 1.2 }
            XCTAssertEqual(controller.seekGeneration, 1)
            XCTAssertEqual(controller.player.rate, 5)
            XCTAssertNil(controller.playerError)
        }
    }

    func testPrematureFastForwardEndRefillsAtSamePosition() async throws {
        let upstream = try RangeFixtureServer(data: videoData())
        try await withPlayback(upstream, proxy: RangeFixtureServer.automaticProxy()) { controller, surface in
            let player = controller.player
            try await waitFor { surface.isReadyForDisplay && player.currentTime().seconds > 0.05 }
            let item = try XCTUnwrap(player.currentItem)
            // Ask AVFoundation to end early once, leaving the actual timeline intact.
            let token = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { note in
                (note.object as? AVPlayerItem)?.forwardPlaybackEndTime = .invalid
            }
            defer { NotificationCenter.default.removeObserver(token) }
            item.forwardPlaybackEndTime = CMTime(seconds: 1.5, preferredTimescale: 600)
            controller.setRate(5)
            try await waitFor { !controller.isSeeking && player.currentTime().seconds > 2 }
            XCTAssertEqual(controller.seekGeneration, 1)
            XCTAssertTrue(controller.fastForwardUnavailable)
            XCTAssertEqual(player.rate, 2)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertNil(controller.playerError)
        }
    }

    func testSavedFastRateFallsBackToTwoWhenKeyframesAreUnavailable() async throws {
        var data = try videoData()
        // Clear starts_with_SAP in the first reference of the fixture's v1 SIDX.
        data[777 + 40 + 8] &= 0x7f
        let upstream = try RangeFixtureServer(data: data)
        try await withPlayback(upstream, proxy: RangeFixtureServer.automaticProxy()) { controller, _ in
            controller.setRate(5)
            let player = controller.player
            try await waitFor { player.currentTime().seconds > 1.2 }
            XCTAssertFalse(controller.usesProxy)
            XCTAssertTrue(controller.fastForwardUnavailable)
            XCTAssertEqual(controller.playbackRate, 2)
            XCTAssertEqual(player.rate, 2)
            // Native AVKit controls can bypass the in-app speed menu.
            player.rate = 5
            try await waitFor { player.rate == 2 && player.currentTime().seconds > 1.6 }
            controller.setRate(1)
            let position = player.currentTime().seconds
            try await waitFor { player.currentTime().seconds > position + 0.3 }
            XCTAssertEqual(player.rate, 1)
            XCTAssertNil(controller.playerError)
        }
    }

    func testDirectHLSPlaysAndSeeksWithoutProxyListener() async throws {
        let requests = Mutex<[String]>([])
        let upstream = try RangeFixtureServer(data: videoData(), responseDelay: { _ in 0 }) { _, headers in
            requests.withLock { $0.append(headers) }
            return false
        }
        let proxy = try RangeFixtureServer.automaticProxy()
        try await withPlayback(upstream, proxy: proxy) { controller, surface in
            try await waitFor { surface.isReadyForDisplay && controller.player.currentTime().seconds > 0.05 }
            let media = requests.withLock { Array($0.dropFirst()) }
            XCTAssertFalse(media.isEmpty)
            XCTAssertTrue(media.allSatisfy { $0.contains("signature=a%2Fb") })
            XCTAssertTrue(media.contains { $0.lowercased().contains("range: bytes=865-") })
            let refererCount = media.filter { $0.lowercased().contains("referer: https://www.bilibili.com/") }.count
            print("DASH_FIXTURE mediaRequests=\(media.count) withReferer=\(refererCount)")
            XCTAssertFalse(controller.usesProxy)
            XCTAssertNil(proxy.safeBaseURL)
            let item = try XCTUnwrap(controller.player.currentItem)
            XCTAssertEqual((item.asset as? AVURLAsset)?.url.scheme, "paladala-hls")
            controller.seek(to: 2.5)
            try await waitFor { !controller.isSeeking && controller.player.currentTime().seconds >= 2.4 }
            XCTAssertTrue(controller.player.currentItem === item)
            XCTAssertNil(controller.playerError)
        }
    }

    func testRejectedCombinedRangeRetriesWithLegacyProbes() async throws {
        let rejected = Mutex(false)
        let upstream = try RangeFixtureServer(data: videoData(), responseDelay: { _ in 0 }) { range, _ in
            guard range.lowerBound == 0 && range.count > 865 else { return false }
            rejected.withLock { $0 = true }
            return true
        }
        let proxy = try RangeFixtureServer.automaticProxy()
        try await withPlayback(upstream, proxy: proxy) { controller, surface in
            try await waitFor { surface.isReadyForDisplay }
            XCTAssertTrue(rejected.withLock { $0 })
            XCTAssertTrue(controller.usesProxy)
            XCTAssertNotNil(proxy.safeBaseURL)
            XCTAssertNil(controller.playerError)
        }
    }

    func testForbiddenMediaSwitchesToProxyWithoutReprobing() async throws {
        let requests = Mutex((preparations: 0, rejected: 0, probes: 0))
        let proxy = try RangeFixtureServer.automaticProxy()
        let upstream = try RangeFixtureServer(data: videoData(), responseDelay: { _ in 0 }) { range, _ in
            let hasListener = proxy.safeBaseURL != nil
            return requests.withLock {
                if range == 0..<1 { $0.probes += 1 }
                if range.lowerBound == 0 && range.count > 865 && $0.preparations == 0 {
                    $0.preparations += 1
                    return false
                }
                if hasListener { return false }
                $0.rejected += 1
                return true
            }
        }
        try await withPlayback(upstream, proxy: proxy) { controller, surface in
            controller.seek(to: 1.5)
            try await waitFor { surface.isReadyForDisplay && controller.player.currentTime().seconds > 1.5 }
            XCTAssertTrue(controller.usesProxy)
            XCTAssertNil(controller.playerError)
            let counts = requests.withLock { $0 }
            XCTAssertEqual(counts.preparations, 1)
            XCTAssertGreaterThan(counts.rejected, 0)
            XCTAssertEqual(counts.probes, 0)
        }
    }

    func testPausedItemPreservesPositionOnMidstreamFallbackAndIgnoresStaleErrors() async throws {
        let upstream = try RangeFixtureServer(data: videoData())
        let proxy = try RangeFixtureServer.automaticProxy()
        try await withPlayback(upstream, proxy: proxy) { controller, surface in
            try await waitFor { surface.isReadyForDisplay && controller.player.currentTime().seconds > 0.1 }
            let old = try XCTUnwrap(controller.player.currentItem)
            XCTAssertFalse(controller.usesProxy)
            // Mirror native AVKit controls, which call AVPlayer directly.
            controller.player.pause()
            controller.seek(to: 2)
            try await waitFor { !controller.isSeeking }
            let position = controller.player.currentTime().seconds
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: old)
            try await waitFor {
                controller.usesProxy && controller.player.currentItem?.status == .readyToPlay &&
                    !controller.isSeeking && controller.player.currentTime().seconds > 1.8
            }
            XCTAssertEqual(controller.player.currentTime().seconds, position, accuracy: 0.1)
            XCTAssertEqual(controller.player.rate, 0)
            let replacement = try XCTUnwrap(controller.player.currentItem)
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: old)
            controller.play()
            try await waitFor { controller.player.currentTime().seconds > position + 0.1 }
            XCTAssertTrue(controller.player.currentItem === replacement)
            XCTAssertNil(controller.playerError)
        }
    }

    func testNativeRateSurvivesMidstreamFallback() async throws {
        let upstream = try RangeFixtureServer(data: videoData())
        let proxy = try RangeFixtureServer.automaticProxy()
        try await withPlayback(upstream, proxy: proxy) { controller, surface in
            try await waitFor { surface.isReadyForDisplay && controller.player.currentTime().seconds > 0.1 }
            let old = try XCTUnwrap(controller.player.currentItem)
            XCTAssertFalse(controller.usesProxy)
            controller.player.rate = 0.5
            try await waitFor { controller.player.currentTime().seconds > 0.35 }
            let position = controller.player.currentTime().seconds
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: old)
            try await waitFor {
                controller.usesProxy && controller.player.currentItem?.status == .readyToPlay &&
                    !controller.isSeeking && controller.player.currentTime().seconds > position + 0.05
            }
            XCTAssertEqual(controller.player.rate, 0.5)
            XCTAssertNil(controller.playerError)
        }
    }

    func testTearDownCancelsPreparationWithoutStartingFallback() async throws {
        let started = Mutex(false)
        let upstream = try RangeFixtureServer(data: videoData()) { _ in
            started.withLock { $0 = true }
            return 0.2
        }
        let proxy = try RangeFixtureServer.automaticProxy()
        try await withPlayback(upstream, proxy: proxy) { controller, _ in
            try await waitFor { started.withLock { $0 } }
            controller.tearDown()
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertNil(controller.player.currentItem)
            XCTAssertNil(controller.playerError)
            XCTAssertNil(proxy.safeBaseURL)
        }
    }
}
