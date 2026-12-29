import AVFoundation
import AVKit
import Darwin
import Foundation
import Synchronization
import UIKit
import XCTest
@testable import Paladala

@MainActor
final class DASHPlaybackBenchmarkTests: XCTestCase {
    private enum Route: String {
        case direct
        case proxy
    }

    func testFirstFrameForDirectAndProxyDASH() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["PALADALA_DASH_BENCHMARK"] == "1",
            "Set PALADALA_DASH_BENCHMARK=1 in the test runner environment to measure first-frame latency."
        )
        let video = try fixtureData(named: "playback-video")
        let audio = try fixtureData(named: "playback-audio")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        for delayMS in [0, 60] {
            // Round zero warms AVKit and the network stack. Each subsequent round
            // measures both routes with fresh upstream URLs, alternating which goes first.
            for round in 0...8 {
                let routes: [Route] = round.isMultiple(of: 2) ? [.proxy, .direct] : [.direct, .proxy]
                for route in routes {
                    try await runTrial(
                        route: route, delayMS: delayMS, round: round,
                        video: video, audio: audio, window: window
                    )
                }
            }
        }
    }

    private func runTrial(
        route: Route, delayMS: Int, round: Int, video: Data, audio: Data, window: UIWindow
    ) async throws {
        let requests = Mutex((video: 0, audio: 0))
        let delay = Double(delayMS) / 1_000
        let videoUpstream = try RangeFixtureServer(data: video) { _ in
            requests.withLock { $0.video += 1 }
            return delay
        }
        defer { videoUpstream.stop() }
        let audioUpstream = try RangeFixtureServer(data: audio) { _ in
            requests.withLock { $0.audio += 1 }
            return delay
        }
        defer { audioUpstream.stop() }
        let trial = "route=\(route.rawValue) delay_ms=\(delayMS) round=\(round)"
        try await waitUntil(for: .seconds(5), polling: .milliseconds(20), "Upstream listeners timed out (\(trial))") {
            videoUpstream.port != nil && audioUpstream.port != nil
        }
        let source = playback(videoPort: try XCTUnwrap(videoUpstream.port), audioPort: try XCTUnwrap(audioUpstream.port))

        let proxy = try RangeFixtureServer.automaticProxy()
        defer { proxy.stop() }
        if route == .proxy {
            // The legacy path already had a warm listener when a play URL resolved.
            try await proxy.ensureListenerAsync()
            try await proxy.waitForListener()
        }

        let surface = AVPlayerViewController()
        surface.showsPlaybackControls = false
        window.rootViewController = surface
        window.makeKeyAndVisible()

        let initialCPU = processCPUMilliseconds()
        let start = ContinuousClock.now
        if route == .proxy { proxy.prewarmProbes(for: source) }
        let controller = PlayerController(
            playback: source, proxyServer: proxy, dashMode: route == .proxy ? .proxyOnly : .automatic
        )
        controller.player.isMuted = true
        surface.player = controller.player
        defer {
            surface.player = nil
            controller.tearDown()
            controller.player.replaceCurrentItem(with: nil)
            window.rootViewController = nil
        }

        // AVKit reports readiness once it has video content to display. A ready
        // AVPlayerItem can precede this, especially while the first fragment loads.
        try await waitUntil(
            for: .seconds(15), polling: .milliseconds(5),
            "First frame timed out (\(trial)): \(String(describing: controller.playerError))"
        ) { surface.isReadyForDisplay }
        let elapsed = start.duration(to: .now).components
        let firstFrameMS = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        let finalCPU = processCPUMilliseconds()
        let requestCount = requests.withLock { $0 }
        let cpuMS = if let initialCPU, let finalCPU {
            String(format: "%.3f", finalCPU - initialCPU)
        } else {
            "unavailable"
        }

        XCTAssertEqual(controller.usesProxy, route == .proxy, trial)
        XCTAssertNil(controller.playerError, trial)
        let item = try XCTUnwrap(controller.player.currentItem, trial)
        let timeAtFirstFrame = controller.player.currentTime().seconds
        let timelineTarget = (timeAtFirstFrame.isFinite ? timeAtFirstFrame : 0) + 0.2
        try await waitUntil(
            for: .seconds(5), polling: .milliseconds(20),
            "Playback did not advance with an enabled audio track (\(trial)): \(String(describing: controller.playerError))"
        ) {
            controller.player.currentTime().seconds > timelineTarget && item.tracks.contains {
                $0.isEnabled && $0.assetTrack?.mediaType == .audio
            }
        }
        XCTAssertTrue(controller.player.currentItem === item, trial)
        XCTAssertEqual(controller.usesProxy, route == .proxy, trial)
        XCTAssertNil(controller.playerError, trial)
        print("DASH_BENCHMARK \(trial) first_frame_ms=\(String(format: "%.3f", firstFrameMS)) "
            + "process_cpu_ms=\(cpuMS) video_requests=\(requestCount.video) audio_requests=\(requestCount.audio)")
    }

    private func fixtureData(named name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "m4s"))
        return try Data(contentsOf: url)
    }

    private func playback(videoPort: UInt16, audioPort: UInt16) -> BiliPlayback {
        let trialID = UUID().uuidString
        return RangeFixtureServer.playback(
            url: URL(string: "http://127.0.0.1:\(videoPort)/\(trialID)/video.m4s")!,
            audioURL: URL(string: "http://127.0.0.1:\(audioPort)/\(trialID)/audio.m4s")!
        )
    }

    private func waitUntil(
        for timeout: Duration, polling interval: Duration, _ message: @autoclosure () -> String,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "DASHPlaybackBenchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: message()])
            }
            try await Task.sleep(for: interval)
        }
    }

    private func processCPUMilliseconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let seconds = usage.ru_utime.tv_sec + usage.ru_stime.tv_sec
        let microseconds = usage.ru_utime.tv_usec + usage.ru_stime.tv_usec
        return Double(seconds) * 1_000 + Double(microseconds) / 1_000
    }
}

// Set PALADALA_BENCH_VIDEOS to opt in to real CDN playback. The guest
// quality menu can advertise more tiers than the response contains, and
// different qn requests can select the same default track. Pin actual IDs.
extension DASHPlaybackBenchmarkTests {
    private struct GuestManifest: Decodable, Sendable {
        struct Streams: Decodable, Sendable {
            let video: [Representation]
            let audio: [Representation]
            let duration: Double
        }
        struct Representation: Decodable, Sendable {
            struct SegmentBase: Decodable, Sendable {
                let initialization: String
                let index_range: String
            }
            let id: Int
            let base_url: URL
            let codecs: String
            let bandwidth: Int
            let width: Int?
            let height: Int?
            let segment_base: SegmentBase?

            func track(duration: Double, mime: String) throws -> BiliDashSource.Track {
                func range(_ value: String) throws -> BiliDashSource.ByteRange {
                    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
                    guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]),
                          start >= 0, end >= start, end < Int64.max else { throw URLError(.cannotParseResponse) }
                    return .init(offset: start, length: end - start + 1)
                }
                guard let base = segment_base, base_url.scheme == "https" else {
                    throw URLError(.badServerResponse)
                }
                let initialization = try range(base.initialization)
                // One origin per track for both arms. A different backup CDN
                // winning the race would confound the transport comparison.
                return .init(baseURL: base_url, backupURLs: [], codecs: codecs, bandwidth: bandwidth,
                             mimeType: mime, initializationRange: initialization,
                             indexRange: try range(base.index_range), mediaStartOffset: initialization.endOffset + 1,
                             totalDuration: duration, width: width, height: height, qualityId: id)
            }
        }
        let dash: Streams
        let accept_quality: [Int]?

        func source(qn: Int, bvid: String) throws -> BiliPlayback {
            let options = dash.video.filter { $0.id == qn && $0.segment_base != nil }
            let avc = options.first { $0.codecs.hasPrefix("avc1.") }
            let hevc = options.first { $0.codecs.hasPrefix("hvc1.1.") }
            let selected = avc?.codecs == "avc1.640033" ? (hevc ?? avc) : (avc ?? hevc)
            let aac = dash.audio.filter { $0.codecs.hasPrefix("mp4a.") && $0.segment_base != nil }
            guard let video = selected, let audio = aac.first(where: { $0.id == 30232 }) ?? aac.first,
                  let referer = URL(string: "https://www.bilibili.com/video/\(bvid)") else {
                throw URLError(.unsupportedURL)
            }
            let tracks = try BiliDashSource(video: video.track(duration: dash.duration, mime: "video/mp4"),
                                            audio: audio.track(duration: dash.duration, mime: "audio/mp4"))
            return BiliPlayback(dash: tracks, fallbackURL: nil, referer: referer)
        }
    }

    private func guestManifest(for video: BiliVideo, client: BilibiliAPIClient) async throws -> GuestManifest {
        let envelope: APIResponse<GuestManifest> = try await client.get(
            baseURL: client.baseURL, path: "/x/player/wbi/playurl",
            queryItems: [
                .init(name: "bvid", value: video.bvid), .init(name: "cid", value: String(video.cid)),
                .init(name: "qn", value: "80"), .init(name: "fnval", value: "4048"),
                .init(name: "fnver", value: "0"), .init(name: "fourk", value: "1"),
                .init(name: "gaia_source", value: "view-card")
            ], signWithWBI: true
        )
        try envelope.requireOK()
        return try XCTUnwrap(envelope.value)
    }

    func testBilibiliCDNPlayback() async throws {
        let env = ProcessInfo.processInfo.environment
        let ids = env["PALADALA_BENCH_VIDEOS"]?.split(separator: ",").map(String.init) ?? []
        try XCTSkipIf(ids.isEmpty, "Set PALADALA_BENCH_VIDEOS to comma-separated Bilibili video IDs.")
        let rounds = min(20, max(0, Int(env["PALADALA_BENCH_ROUNDS"] ?? "") ?? 6))
        let seconds = min(20, max(1, Int(env["PALADALA_BENCH_SECONDS"] ?? "") ?? 5))
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = BilibiliAPIClient(session: session)
        let signedIn = await client.hasAuthenticatedSession()
        XCTAssertFalse(signedIn, "The guest benchmark must not attach an account")
        print("DASH_LIVE_ACCESS signed_in=\(signedIn) rounds=\(rounds) seconds=\(seconds)")
        var videos: [BiliVideo] = []
        for id in ids {
            let video = try await client.videoDetail(bvid: id)
            print("DASH_LIVE_VIDEO bvid=\(video.bvid) cid=\(video.cid) title=\(video.title)")
            videos.append(video)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        defer { window.isHidden = true; previous?.makeKey() }

        // Compare single-connection loopback to native AVPlayer. No prefetch
        // identity, persistent changes to app preferences or competing BTR.
        let suite = "DASHGuest.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: BTRSettings.enabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        var expectedTiers = Set<String>()
        var measuredTiers = Set<String>()
        for round in 0...rounds {
            for index in videos.indices {
                let video = videos[(index + round) % videos.count]
                let apiStart = ContinuousClock.now
                let manifest = try await guestManifest(for: video, client: client)
                let apiMS = milliseconds(apiStart)
                let tiers = Set(manifest.dash.video.map(\.id)).sorted()
                XCTAssertFalse(tiers.isEmpty, "The guest manifest has no video representations")
                print("DASH_LIVE_MANIFEST bvid=\(video.bvid) round=\(round) api_ms=\(number(apiMS))"
                    + " tiers=\(tiers) advertised=\(manifest.accept_quality ?? [])")
                let indexedTiers = Array(tiers.enumerated())
                let order = (round / 2).isMultiple(of: 2) ? indexedTiers : Array(indexedTiers.reversed())
                for (tierIndex, quality) in order {
                    let tier = "\(video.bvid)/\(quality)"
                    expectedTiers.insert(tier)
                    let source = try manifest.source(qn: quality, bvid: video.bvid)
                    let dash = try XCTUnwrap(source.dash)
                    let audio = try XCTUnwrap(dash.audio)
                    let tag = "bvid=\(video.bvid) round=\(round) qn=\(quality) codec=\(dash.video.codecs)"
                        + " resolution=\(dash.video.width ?? 0)x\(dash.video.height ?? 0) bitrate=\(dash.video.bandwidth)"
                        + " aq=\(audio.qualityId ?? 0) abr=\(audio.bandwidth) vhost=\(dash.video.baseURL.host ?? "-")"
                        + " ahost=\(audio.baseURL.host ?? "-")"
                    // The index is stable when the tier order reverses, so even a
                    // two-round comparison starts each tier once on each route.
                    let directFirst = (round + tierIndex).isMultiple(of: 2)
                    let routes: [Route] = directFirst ? [.direct, .proxy] : [.proxy, .direct]
                    var success = 0
                    for (sequence, route) in routes.enumerated() {
                        try await Task.sleep(for: .milliseconds(500))
                        if try await measureLive(source: source, route: route, trial: "\(tag) order=\(sequence + 1)",
                                                 seconds: seconds, window: window, defaults: defaults) {
                            success += 1
                        }
                    }
                    if (round > 0 || rounds == 0) && success == 2 { measuredTiers.insert(tier) }
                }
            }
        }
        XCTAssertEqual(measuredTiers, expectedTiers, "Every video and quality needs a successful pair")
    }

    private func milliseconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant = .now) -> Double {
        let elapsed = from.duration(to: to).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    private func number(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func measureLive(
        source: BiliPlayback, route: Route, trial: String, seconds: Int,
        window: UIWindow, defaults: UserDefaults
    ) async throws -> Bool {
        let proxy = LocalHLSProxyServer(port: 0, btrDefaults: defaults)
        defer { proxy.stop() }
        if route == .proxy {
            try await proxy.ensureListenerAsync()
            try await proxy.waitForListener()
        }
        let surface = AVPlayerViewController()
        surface.showsPlaybackControls = false
        window.rootViewController = surface
        window.makeKeyAndVisible()
        let wallStart = Date()
        let initialCPU = try XCTUnwrap(processCPUMilliseconds())
        let start = ContinuousClock.now
        if route == .proxy { proxy.prewarmProbes(for: source) }
        let controller = PlayerController(
            playback: source, proxyServer: proxy, dashMode: route == .proxy ? .proxyOnly : .automatic
        )
        controller.player.isMuted = true
        surface.player = controller.player
        defer {
            surface.player = nil
            controller.tearDown()
            controller.player.replaceCurrentItem(with: nil)
            window.rootViewController = nil
        }

        let tag = "DASH_LIVE_SAMPLE \(trial) requested=\(route.rawValue)"
        func fallbackCause() -> String {
            guard route == .direct && controller.usesProxy else { return "none" }
            let entry = DiagnosticLogger.shared.events.last { event in
                event.timestamp >= wallStart && event.message.hasPrefix("Direct DASH ") &&
                    event.message.hasSuffix("fell back to proxy")
            }
            if let source = entry?.details?["source"] as? String { return source }
            return entry == nil ? "unknown" : "preparation"
        }
        while !surface.isReadyForDisplay {
            if controller.playerError != nil || start.duration(to: .now) > .seconds(25) {
                let reason = controller.playerError == nil ? "timeout" : "player_error"
                // A synchronous AVPlayerItem.errorLog() can block on a
                // stalled media service. Use the controller's snapshot.
                let code: Int
                if case .proxyFailed(let status)? = controller.playerError { code = status } else { code = 0 }
                print("\(tag) outcome=\(reason) elapsed_ms=\(number(milliseconds(start)))"
                    + " uses_proxy=\(controller.usesProxy) fallback=\(fallbackCause()) error_code=\(code)")
                return false
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let first = ContinuousClock.now
        let firstCPU = try XCTUnwrap(processCPUMilliseconds())
        guard let item = controller.player.currentItem, let url = (item.asset as? AVURLAsset)?.url else {
            print("\(tag) outcome=missing_item fallback=\(fallbackCause())")
            return false
        }
        let isDirect = url.scheme == "paladala-hls" && proxy.safeBaseURL == nil && !controller.usesProxy
        let isProxy = url.host == "127.0.0.1" && proxy.safeBaseURL != nil && controller.usesProxy
        let actual = isDirect ? "direct" : (isProxy ? "proxy" : "unknown")

        // Use a fixed wall-clock window for playback CPU. Record the media
        // progress separately so stalls cannot masquerade as efficiency.
        // AVKit can signal a displayable still frame before the audio
        // clock starts. Wait for the media clock to pass 1 s first.
        while controller.player.currentTime().seconds < 1 && first.duration(to: .now) < .seconds(6)
                && controller.player.currentItem === item && controller.playerError == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let steadyStart = ContinuousClock.now
        let steadyCPU = try XCTUnwrap(processCPUMilliseconds())
        let firstTime = controller.player.currentTime().seconds
        try await Task.sleep(until: steadyStart.advanced(by: .seconds(seconds)), clock: .continuous)
        let end = ContinuousClock.now
        let endCPU = try XCTUnwrap(processCPUMilliseconds())
        let progress = controller.player.currentTime().seconds - firstTime
        let audio = item.tracks.contains { $0.isEnabled && $0.assetTrack?.mediaType == .audio }
        let size = item.presentationSize
        let sameItem = controller.player.currentItem === item
        // AVKit can present the same 852x480 rendition as 853x480 on
        // both routes. Keep the reported dimensions for pair validation.
        let width = Int(exactly: size.width.rounded(.towardZero)) ?? 0
        let height = Int(exactly: size.height.rounded(.towardZero)) ?? 0
        let declaredWidth = source.dash?.video.width ?? 0
        let rendered = width > 0 && declaredWidth > 0 && height > 0 && height == source.dash?.video.height
            && abs(width - declaredWidth) <= 1
        let elapsed = milliseconds(steadyStart, end)
        let outcome: String
        if route == .direct && (controller.usesProxy || isProxy) {
            outcome = "fallback"
        } else if actual != route.rawValue || !sameItem || !rendered || !audio || controller.playerError != nil {
            outcome = "invalid"
        } else if !firstTime.isFinite || firstTime < 1 || !progress.isFinite || progress < Double(seconds) - 0.30 {
            outcome = "stalled"
        } else {
            outcome = "ok"
        }
        print("\(tag) actual=\(actual) outcome=\(outcome) first_frame_ms=\(number(milliseconds(start, first)))"
            + " startup_cpu_ms=\(number(firstCPU - initialCPU)) playback_cpu_ms=\(number(endCPU - steadyCPU))"
            + " playback_ms=\(number(elapsed)) playback_cpu_ms_per_s=\(number((endCPU - steadyCPU) * 1000 / elapsed))"
            + " to_1s_ms=\(number(milliseconds(start, steadyStart))) start_media_s=\(number(firstTime)) fallback=\(fallbackCause())"
            + " progress_s=\(number(progress)) audio=\(audio) size=\(width)x\(height)"
            + " same_item=\(sameItem) proxy_bytes=\(proxy.byteCount)")
        return outcome == "ok"
    }
}
