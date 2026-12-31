import XCTest
@testable import Paladala

/// Tests for `LaunchMetrics` (PR-A Task 6).
///
/// The new event cases (firstFeedCached, firstTabInteractive,
/// proxyListenerRequested, proxyListenerReady) need to be recorded
/// in order, with the full key (event + tag) on the milestone so
/// each tab fires independently.
final class LaunchMetricsTests: XCTestCase {
    func test_mark_appendsMilestoneInOrder() {
        // Isolated instance — the shared singleton is mutated
        // concurrently by the host app's own launch milestones,
        // which makes position-based assertions non-deterministic
        // (and can crash with an index-out-of-range when the app
        // emits between two test marks).
        let m = LaunchMetrics()
        m.mark(.firstFeedCached)
        m.mark(.firstTabInteractive(tag: .home))
        XCTAssertEqual(m.milestones.count, 2)
        XCTAssertEqual(m.milestones[0].eventName, "firstFeedCached")
        XCTAssertEqual(m.milestones[1].eventName, "firstTabInteractive.home")
    }

    func test_mark_firesOncePerEvent() {
        let m = LaunchMetrics()
        m.mark(.firstFeedCached)
        m.mark(.firstFeedCached)
        XCTAssertEqual(m.milestones.count, 1)
    }

    func test_mark_firstTabInteractive_firesOncePerTag() {
        let m = LaunchMetrics()
        m.mark(.firstTabInteractive(tag: .home))
        m.mark(.firstTabInteractive(tag: .home))
        m.mark(.firstTabInteractive(tag: .dynamic))
        XCTAssertEqual(
            m.milestones.map(\.eventName),
            ["firstTabInteractive.home", "firstTabInteractive.dynamic"]
        )
    }
}

final class CDNMeasurementTests: XCTestCase {
    private actor Counter {
        private var running = 0
        private(set) var peak = 0

        func probe(_ node: CDNManager.Node) async -> CDNManager.SpeedResult {
            running += 1
            peak = max(peak, running)
            try? await Task.sleep(for: .milliseconds(5))
            running -= 1
            return CDNManager.SpeedResult(node: node, latencyMs: Int(node.host), statusCode: nil, error: nil)
        }
    }

    func testLargeListBoundsConcurrencyAndReturnsEveryNodeByLatency() async {
        let counter = Counter()
        let nodes = (1...49).reversed().map { CDNManager.Node(host: String($0), region: "fixture") }
        let results = await CDNManager.measure(nodes: nodes) { await counter.probe($0) }
        let peak = await counter.peak
        XCTAssertLessThanOrEqual(peak, 16)
        XCTAssertGreaterThan(peak, 1)
        XCTAssertEqual(results.map(\.node), Array(nodes.reversed()))
    }
}

@MainActor
final class DiagnosticLoggerTests: XCTestCase {
    func testLogHistorySupportsSuffixReverseAndClearAfterWrapping() {
        var history = LogHistory<Int>(capacity: 3)
        for number in 1...8 { history.append(number) }
        XCTAssertEqual(Array(history.suffix(2)), [7, 8])
        XCTAssertEqual(Array(history.reversed()), [8, 7, 6])
        history.removeAll()
        XCTAssertTrue(history.isEmpty)
        history.append(9)
        XCTAssertEqual(Array(history), [9])
    }

    func test_rehydratesLast500ValidRecentEntriesAcrossBlocks() async throws {
        let (url, diskQueue) = makeLogDestination()
        defer { try? FileManager.default.removeItem(at: url) }

        let now = Date()
        let oldDate = now.addingTimeInterval(-25 * 3600)
        let longMessage = String(repeating: "跨", count: 50_000)
        var data = Data()
        for index in 0..<520 {
            if index == 510 {
                data.append(try entry("expired", timestamp: oldDate))
                data.append(0x0A)
                data.append(try entry("unknown category", timestamp: now, category: "UNKNOWN"))
                data.append(0x0A)
                data.append(contentsOf: [0xFF, 0x0A])
            }
            data.append(try entry(index == 511 ? longMessage : "entry \(index)", timestamp: now))
            if index < 519 { data.append(0x0A) }
        }
        try data.write(to: url)

        let logger = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        await flush(diskQueue)

        let expected = (20..<520).map { $0 == 511 ? longMessage : "entry \($0)" }
        XCTAssertTrue(logger.events.map(\.message) == expected)
        XCTAssertEqual(logger.events.first?.details?["value"] as? String, "fixture")
    }

    func test_rehydrationRetainsLaunchEventsInMemoryAndAppendsThemOnceOnDisk() async throws {
        let (url, diskQueue) = makeLogDestination()
        defer { try? FileManager.default.removeItem(at: url) }
        var data = try entry("previous launch")
        data.append(0x0A)
        try data.write(to: url)

        let logger = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        logger.log(.app, "current launch", details: ["count": 2])
        await flush(diskQueue)

        XCTAssertEqual(logger.events.map(\.message), ["previous launch", "current launch"])
        XCTAssertEqual(logger.events.last?.details?["count"] as? Int, 2)
        let reloaded = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        await flush(diskQueue)
        XCTAssertEqual(reloaded.events.map(\.message), ["previous launch", "current launch"])
        XCTAssertEqual(reloaded.events.last?.details?["count"] as? String, "2")
    }

    func test_clearDuringRehydrationKeepsOnlyLaterEvents() async throws {
        let (url, diskQueue) = makeLogDestination()
        defer { try? FileManager.default.removeItem(at: url) }
        var data = try entry("previous launch")
        data.append(0x0A)
        try data.write(to: url)

        let logger = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        logger.log(.app, "before clear")
        logger.clearHistory()
        logger.log(.app, "after clear")
        await flush(diskQueue)

        XCTAssertEqual(logger.events.map(\.message), ["after clear"])
        let reloaded = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        await flush(diskQueue)
        XCTAssertEqual(reloaded.events.map(\.message), ["after clear"])
    }

    func test_wrappedHistoryRetainsNewestEventsInOrderWithoutDroppingDiskEntries() async throws {
        let (url, diskQueue) = makeLogDestination()
        defer { try? FileManager.default.removeItem(at: url) }
        let logger = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)

        for index in 0..<503 {
            logger.log(.playback, "segment \(index)", details: ["index": index])
        }

        let expected = (3..<503).map { "segment \($0)" }
        XCTAssertEqual(logger.events.map(\.message), expected)
        XCTAssertEqual(logger.events.last?.details?["index"] as? Int, 502)
        await flush(diskQueue)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 503)

        let reloaded = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        await flush(diskQueue)
        XCTAssertEqual(reloaded.events.map(\.message), expected)
        XCTAssertEqual(reloaded.events.last?.details?["index"] as? String, "502")
    }

    func test_appendIsolatesPartialEntryAfterAnInterruptedWrite() async throws {
        let (url, diskQueue) = makeLogDestination()
        defer { try? FileManager.default.removeItem(at: url) }
        var data = try entry("before interruption")
        data.append(contentsOf: "\n{\"message\":\"partial".utf8)
        try data.write(to: url)

        let logger = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        logger.log(.proxy, "first after recovery")
        logger.log(.proxy, "second after recovery")
        let reloaded = DiagnosticLogger(logFileURL: url, diskQueue: diskQueue)
        await flush(diskQueue)

        let expected = ["before interruption", "first after recovery", "second after recovery"]
        XCTAssertEqual(logger.events.map(\.message), expected)
        XCTAssertEqual(reloaded.events.map(\.message), expected)
    }

    private func makeLogDestination() -> (URL, DispatchQueue) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jsonl")
        return (url, DispatchQueue(label: "PaladalaTests.diagnosticLogger"))
    }

    private func entry(_ message: String, timestamp: Date = Date(), category: String = "APP") throws -> Data {
        struct Fixture: Encodable {
            let timestamp: Date
            let category: String
            let message: String
            let details = ["value": "fixture"]
        }
        return try JSONEncoder().encode(Fixture(timestamp: timestamp, category: category, message: message))
    }

    private func flush(_ diskQueue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            diskQueue.async {
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }
}
