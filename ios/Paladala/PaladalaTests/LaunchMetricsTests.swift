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

@MainActor
final class DiagnosticLoggerTests: XCTestCase {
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
