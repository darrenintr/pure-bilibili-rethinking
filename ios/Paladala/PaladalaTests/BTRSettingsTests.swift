import XCTest
@testable import Paladala

final class BTRSettingsTests: XCTestCase {
    func testDefaultAndExistingPreferences() throws {
        let suite = "BTRSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(BTRSettings(defaults: defaults).enabled)
        XCTAssertNil(BTRSettings(defaults: defaults).manualLimit)
        defaults.set(false, forKey: "paladala.btrEnabled")
        defaults.set(5, forKey: "paladala.btrThreads")
        XCTAssertFalse(BTRSettings(defaults: defaults).enabled)
        XCTAssertEqual(BTRSettings(defaults: defaults).manualLimit, 5)
        defaults.set(90, forKey: "paladala.btrThreads")
        XCTAssertEqual(BTRSettings(defaults: defaults).manualLimit, 8)
        defaults.set(-1, forKey: "paladala.btrThreads")
        XCTAssertEqual(BTRSettings(defaults: defaults).manualLimit, 1)
    }

    func testAutoRespondsToDeliverySpeedAndRateLimiting() {
        var adaptive = BTRAdaptiveLimit()
        let start = ContinuousClock.now
        adaptive.record(elapsed: 1.7, duration: 2, connections: 6, now: start)
        XCTAssertEqual(adaptive.limit, 8)
        adaptive.record(elapsed: 0.2, duration: 2, connections: 8, now: start)
        XCTAssertEqual(adaptive.limit, 7)
        adaptive.record(elapsed: 0.1, duration: 2, connections: 2, now: start)
        XCTAssertEqual(adaptive.limit, 7, "A small segment cannot measure the full connection limit")
        adaptive.backOff(now: start)
        XCTAssertEqual(adaptive.limit, 3)
        adaptive.record(elapsed: 2, duration: 2, connections: 3, now: start + .seconds(10))
        XCTAssertEqual(adaptive.limit, 3)
        adaptive.record(elapsed: 2, duration: 2, connections: 3, now: start + .seconds(31))
        XCTAssertEqual(adaptive.limit, 5)
    }

    func testPlansRespectSizeManualOverrideAndExactByteBoundaries() throws {
        let suite = "BTRSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var adaptive = BTRAdaptiveLimit()
        adaptive.backOff()
        let range: Range<Int64> = 1281..<9_123_457
        func plan(_ bytes: Range<Int64>) -> BTRSegmentPlan? {
            BTRSegmentPlan(range: bytes, settings: BTRSettings(defaults: defaults), adaptive: adaptive)
        }
        XCTAssertNil(plan(0..<524_287))
        XCTAssertEqual(plan(0..<524_288)?.connections, 2)
        XCTAssertEqual(plan(range)?.connections, 3)
        for count in 2...8 {
            defaults.set(count, forKey: BTRSettings.threadsKey)
            let result = try XCTUnwrap(plan(range))
            XCTAssertEqual(result.connections, count)
            XCTAssertFalse(result.automatic)
            var cursor = range.lowerBound
            for chunk in result.chunks {
                XCTAssertEqual(chunk.lowerBound, cursor)
                XCTAssertFalse(chunk.isEmpty)
                XCTAssertLessThanOrEqual(chunk.count, 512 * 1024)
                cursor = chunk.upperBound
            }
            XCTAssertEqual(cursor, range.upperBound)
        }
        defaults.set(1, forKey: BTRSettings.threadsKey)
        XCTAssertNil(plan(range))
        defaults.set(0, forKey: BTRSettings.threadsKey)
        defaults.set(false, forKey: BTRSettings.enabledKey)
        XCTAssertNil(plan(range))
    }

    func testDirectPlaybackPreferenceAndAutomaticTakeover() throws {
        let suite = "BTRSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LocalHLSProxyServer(btrDefaults: defaults)
        defer { server.stop() }
        func prepared(bytes: Int64) -> LocalHLSProxyServer.PreparedPlayback {
            let index = TrackSegmentIndex(
                initializationRange: 0..<512,
                fragments: [MediaFragment(byteRange: 1024..<(1024 + bytes), startTime: 0,
                                          duration: 2, startsWithSAP: true, startPrefixHex: nil)],
                timescale: 1, firstMediaOffset: 1024, sidxRange: nil, totalDuration: 2
            )
            return .init(video: .init(index: index, upstreamIndex: 0), audio: nil)
        }
        let large = prepared(bytes: 2_000_000)
        XCTAssertFalse(server.prefersManualBTR)
        XCTAssertTrue(server.shouldAccelerateStall(large))
        XCTAssertFalse(server.shouldAccelerateStall(prepared(bytes: 128_000)))
        defaults.set(1, forKey: BTRSettings.threadsKey)
        XCTAssertFalse(server.prefersManualBTR)
        XCTAssertFalse(server.shouldAccelerateStall(large))
        defaults.set(4, forKey: BTRSettings.threadsKey)
        XCTAssertTrue(server.prefersManualBTR)
        XCTAssertFalse(server.shouldAccelerateStall(large))
        defaults.set(false, forKey: BTRSettings.enabledKey)
        XCTAssertFalse(server.prefersManualBTR)
        defaults.set(0, forKey: BTRSettings.threadsKey)
        XCTAssertFalse(server.shouldAccelerateStall(large))
    }

    func testUpstreamNoticeIsInAppBundle() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "BTR-LICENSE", withExtension: nil))
        let notice = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(notice.contains("Copyright (c) 2026 Bilibili-thread-ripper contributors"))
        XCTAssertTrue(notice.contains("MIT License"))
    }
}
