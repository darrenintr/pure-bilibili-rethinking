import Combine
import XCTest
@testable import Paladala

/// Tests for `LoadState<T>` — the load/error/empty helper that
/// 20+ ViewModels in `AccountContentViews` /
/// `ViewModels.swift` / `UPProfileView.swift` were re-implementing
/// by hand.  The bug surface that motivated the extraction:
///
/// - `HistoryListViewModel.load` set `items = []` and
///   `nextCursor = nil` on the catch branch — easy to forget
///   one of those fields if a new sibling state field is added.
/// - `ShortVideoFeedViewModel.load` had `guard !isLoading else
///   { return }` but the others didn't — so two parallel taps
///   could race the same `load()` and one would overwrite the
///   other's `videos` with a stale result.
///
/// `LoadState` codifies both invariants so future regressions
/// are caught by `XCTestCase` instead of by user-visible flicker.
@MainActor
final class LoadStateTests: XCTestCase {

    func test_initialState_isEmpty() {
        let state = LoadState<[Int]>()
        XCTAssertNil(state.value)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertNil(state.errorMessage)
    }

    func test_load_success_assignsValue_andClearsError() async {
        let state = LoadState<[Int]>()
        await state.load(
            { [1, 2, 3] },
            errorText: "載入失敗"
        )
        XCTAssertEqual(state.value, [1, 2, 3])
        XCTAssertFalse(state.isLoading)
        XCTAssertNil(state.errorMessage)
    }

    func test_load_error_setsMessage_andClearsValue() async {
        let state = LoadState<[Int]>(value: [99])
        await state.load(
            { throw TestError.boom },
            errorText: "載入失敗"
        )
        XCTAssertNil(state.value, "error path must clear the previous value")
        XCTAssertEqual(state.errorMessage, "載入失敗")
        XCTAssertFalse(state.isLoading)
    }

    func test_load_clearsError_atTop() async {
        // Set up an error state from a prior call.
        let state = LoadState<[Int]>()
        await state.load(
            { throw TestError.boom },
            errorText: "first failure"
        )
        XCTAssertEqual(state.errorMessage, "first failure")

        // A successful reload must clear the prior error and assign.
        await state.load(
            { [42] },
            errorText: "second failure"
        )
        XCTAssertEqual(state.value, [42])
        XCTAssertNil(state.errorMessage)
    }

    func test_load_concurrentCalls_secondIsNoOp() async {
        // Two parallel loads on the same LoadState: the second
        // must short-circuit (mirrors `ShortVideoFeedViewModel`'s
        // `guard !isLoading else { return }`).  We assert by
        // observing `workInvocations` — the work closure must
        // not be called twice.
        let state = LoadState<[Int]>()
        var workInvocations = 0
        let work: @MainActor () async throws -> [Int] = {
            workInvocations += 1
            // Yield so the second load has a chance to enter
            // while the first is still inside its critical
            // section.
            await Task.yield()
            return [1]
        }
        let first = Task { await state.load(work, errorText: "err") }
        let second = Task { await state.load(work, errorText: "err") }
        await first.value
        await second.value
        XCTAssertEqual(workInvocations, 1, "second load must short-circuit while isLoading")
        XCTAssertEqual(state.value, [1])
    }

    func test_loadMore_appendsResult_onSuccess() async {
        let state = LoadState<[Int]>(value: [1, 2])
        await state.loadMore(
            { [3, 4] },
            append: { existing, next in existing + next },
            errorText: "載入更多失敗"
        )
        XCTAssertEqual(state.value, [1, 2, 3, 4])
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertNil(state.errorMessage)
    }

    func test_loadMore_preservesValue_onFailure() async {
        // The original `HistoryListViewModel.loadMore` only set
        // `errorMessage` on failure — the existing items stayed
        // on screen so the user could see the inline error
        // banner without losing the partial result.  Codify that
        // here.
        let state = LoadState<[Int]>(value: [1, 2])
        await state.loadMore(
            { throw TestError.boom },
            append: { existing, next in existing + next },
            errorText: "載入更多失敗"
        )
        XCTAssertEqual(state.value, [1, 2], "loadMore failure must NOT clear existing value")
        XCTAssertEqual(state.errorMessage, "載入更多失敗")
        XCTAssertFalse(state.isLoadingMore)
    }

    func test_loadMore_noOp_whenValueIsNil() async {
        // Without a first page there is nothing to append to —
        // the original `HistoryListViewModel.loadMore` had a
        // `let cursor = nextCursor else { return }` guard that
        // served the same purpose.  `LoadState` enforces this
        // by skipping when `value == nil`.
        let state = LoadState<[Int]>()
        var workInvocations = 0
        await state.loadMore(
            {
                workInvocations += 1
                return [1]
            },
            append: { existing, next in existing + next },
            errorText: "err"
        )
        XCTAssertEqual(workInvocations, 0)
        XCTAssertNil(state.value)
    }

    func test_loadMore_noOp_whenLoading() async {
        // Keep the first load in progress. Two independent async lets
        // could run sequentially or start the pagination request first.
        let state = LoadState<[Int]>(value: [1])
        await state.load({
            XCTAssertTrue(state.isLoading)
            await state.loadMore({
                XCTFail("Pagination must not start during a refresh")
                return [3]
            }, append: +, errorText: "e")
            return [2]
        }, errorText: "e")
        XCTAssertEqual(state.value, [2])
    }

    func test_reset_clearsEverything() async {
        let state = LoadState<[Int]>()
        await state.load({ [1] }, errorText: "e")
        XCTAssertEqual(state.value, [1])
        state.reset()
        XCTAssertNil(state.value)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.isLoadingMore)
        XCTAssertNil(state.errorMessage)
    }

    private enum TestError: Error {
        case boom
    }
}

@MainActor
final class DownloadLifecycleTests: XCTestCase {
    @Published private var records: [DownloadRecord] = []
    @Published private var transfers: [String: VideoDownloadState] = [:]

    func testCancelledSegmentCallbacksCannotClaimTasksFromARestart() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.invalid/segment")!
        let old = session.downloadTask(with: url)
        let otherVideo = session.downloadTask(with: url)
        let replacement = session.downloadTask(with: url)
        old.taskDescription = "BV123|video|part0|100-199"
        replacement.taskDescription = old.taskDescription
        otherVideo.taskDescription = "BV1234|video|part0|100-199"

        var registry = DownloadSegmentRegistry()
        registry.register(old, bvid: "BV123")
        registry.register(otherVideo, bvid: "BV1234")
        registry.cancel(bvid: "BV123")
        registry.register(replacement, bvid: "BV123")

        XCTAssertEqual(registry.bvid(for: otherVideo.taskIdentifier), "BV1234")
        XCTAssertEqual(otherVideo.state, .suspended)
        XCTAssertTrue([.canceling, .completed].contains(old.state))
        XCTAssertNil(registry.bvid(for: old.taskIdentifier))
        XCTAssertNil(registry.remove(taskID: old.taskIdentifier))
        XCTAssertEqual(registry.remove(taskID: replacement.taskIdentifier), "BV123")
        XCTAssertNil(registry.remove(taskID: replacement.taskIdentifier))
    }

    func testDownloadRejectsIgnoredTruncatedAndShiftedRanges() {
        func matches(_ range: String, _ response: String, _ bytes: Int64, status: Int = 206) -> Bool {
            DownloadManager.matchesSegment(requested: range, status: status, contentRange: response, bytes: bytes)
        }
        XCTAssertTrue(matches("bytes=20-39", "bytes 20-39/60", 20))
        XCTAssertTrue(matches("bytes=20-", "bytes 20-59/60", 40))
        XCTAssertFalse(matches("bytes=20-39", "bytes 0-59/60", 60, status: 200))
        XCTAssertFalse(matches("bytes=20-39", "bytes 20-39/60", 19))
        XCTAssertFalse(matches("bytes=20-39", "bytes 21-40/60", 20))
        XCTAssertFalse(matches("bytes=20-", "bytes 20-49/60", 30))
    }

    func testMediaPartsCoverTheAvailableRangeWithoutCountingEmptyParts() {
        XCTAssertEqual(DownloadManager.mediaPartRanges(start: 100, total: 102), [100...100, 101...101])
        XCTAssertEqual(DownloadManager.mediaPartRanges(start: 100, total: 110), [100...102, 103...105, 106...108, 109...109])
        XCTAssertTrue(DownloadManager.mediaPartRanges(start: 100, total: 100).isEmpty)
        XCTAssertTrue(DownloadManager.mediaPartRanges(start: 100, total: nil).isEmpty)
    }

    func testPartAssemblyPublishesConcatenatedBytesAndRemovesParts() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let first = directory.appendingPathComponent("video.part0")
        let second = directory.appendingPathComponent("video.part1")
        try Data([0, 1]).write(to: first)
        try Data([2, 3]).write(to: second)

        XCTAssertTrue(DownloadManager.assemblePartsIfNeeded(staging: directory, label: "video"))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("video.media")), Data([0, 1, 2, 3]))
        XCTAssertFalse(fm.fileExists(atPath: first.path))
        XCTAssertFalse(fm.fileExists(atPath: second.path))
    }

    func testAbandonedStagingSnapshotKeepsFilesAndLaterAttempts() throws {
        let files = FileManager.default
        let directory = temporaryStoreRoot()
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let legacy = directory.appendingPathComponent("BV1234567890", isDirectory: true)
        let attempt = directory.appendingPathComponent("BV1234567890-\(UUID())", isDirectory: true)
        let unrelated = directory.appendingPathComponent("unrelated", isDirectory: true)
        let ordinaryFile = directory.appendingPathComponent("BV1234567890-\(UUID())")
        for entry in [legacy, attempt, unrelated] {
            try files.createDirectory(at: entry, withIntermediateDirectories: false)
        }
        try Data().write(to: ordinaryFile)

        let abandoned = DownloadManager.abandonedStagingDirectories(in: directory)
        let laterAttempt = directory.appendingPathComponent("BV1234567890-\(UUID())", isDirectory: true)
        try files.createDirectory(at: laterAttempt, withIntermediateDirectories: false)
        XCTAssertEqual(Set(abandoned.map(\.lastPathComponent)), Set([legacy, attempt].map(\.lastPathComponent)))
        for entry in abandoned { try files.removeItem(at: entry) }
        XCTAssertTrue(files.fileExists(atPath: laterAttempt.path))
        XCTAssertTrue(files.fileExists(atPath: unrelated.path))
        XCTAssertTrue(files.fileExists(atPath: ordinaryFile.path))
    }

    func testStoreHydratesPurgedDownloadRecordBeforeCheckingBytes() throws {
        let files = FileManager.default
        let root = temporaryStoreRoot()
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let purged = makeRecord(bvid: "purged")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([purged]).write(to: root.appendingPathComponent("manifest.json"))

        let store = DownloadStore(rootURL: root)
        XCTAssertEqual(store.record(for: purged.bvid), purged)
        XCTAssertFalse(store.verifyLocalBytes(for: purged))
        XCTAssertNil(store.localPlayback(for: purged))
    }

    func testStoreReportsPromotionFailureWithoutPublishingARecord() async {
        let root = temporaryStoreRoot()
        let store = DownloadStore(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let record = makeRecord(bvid: "offline")
        let completed = XCTestExpectation(description: "Promotion fails with no staging directory")
        store.add(record) { success in
            XCTAssertFalse(success)
            completed.fulfill()
        }
        let outcome = await XCTWaiter.fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(outcome, .completed)
        XCTAssertNil(store.record(for: record.bvid))
    }

    func testStorePersistsQueuedAddsAndRemovalInOrder() async throws {
        let fm = FileManager.default
        let root = temporaryStoreRoot()
        let store = DownloadStore(rootURL: root)
        defer { try? fm.removeItem(at: root) }

        let first = makeRecord(bvid: "first", date: 1)
        let second = makeRecord(bvid: "second", date: 2)
        try stage(first, in: store, bytes: Data([1]))
        try stage(second, in: store, bytes: Data([2]))
        let addedFirst = XCTestExpectation(description: "First add is committed")
        let addedSecond = XCTestExpectation(description: "Second add includes both records")
        let removed = XCTestExpectation(description: "Removal preserves the second record")

        store.add(first) { success in
            XCTAssertTrue(success)
            let reloaded = DownloadStore(rootURL: root)
            XCTAssertEqual(reloaded.records, [first])
            XCTAssertTrue(reloaded.verifyLocalBytes(for: first))
            XCTAssertEqual(reloaded.localPlayback(for: first)?.localContext?.mergedVideo,
                           reloaded.readyDirectory(for: first.bvid).appendingPathComponent("video.mp4"))
            addedFirst.fulfill()
        }
        store.add(second) { success in
            XCTAssertTrue(success)
            XCTAssertEqual(DownloadStore(rootURL: root).records, [second, first])
            addedSecond.fulfill()
        }
        store.remove(bvid: first.bvid) { success in
            XCTAssertTrue(success)
            XCTAssertEqual(DownloadStore(rootURL: root).records, [second])
            removed.fulfill()
        }

        let outcome = await XCTWaiter.fulfillment(of: [addedFirst, addedSecond, removed], timeout: 5, enforceOrder: true)
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(store.records, [second])
        XCTAssertFalse(fm.fileExists(atPath: store.readyDirectory(for: first.bvid).path))
        XCTAssertTrue(store.verifyLocalBytes(for: second))
    }

    func testStoreRollsBackPromotionsAndRemovalWhenManifestCannotBeWritten() async throws {
        let fm = FileManager.default
        let root = temporaryStoreRoot()
        let store = DownloadStore(rootURL: root)
        defer { try? fm.removeItem(at: root) }

        let original = makeRecord(bvid: "saved", date: 1)
        let replacement = makeRecord(bvid: original.bvid, date: 2)
        let newRecord = makeRecord(bvid: "unsaved", date: 3)
        let originalBytes = Data([1])
        try stage(original, in: store, bytes: originalBytes)
        let saved = XCTestExpectation(description: "Original record is committed")
        store.add(original) { success in
            XCTAssertTrue(success)
            saved.fulfill()
        }
        let savedOutcome = await XCTWaiter.fulfillment(of: [saved], timeout: 5)
        XCTAssertEqual(savedOutcome, .completed)

        let manifest = root.appendingPathComponent("manifest.json")
        let originalManifest = try Data(contentsOf: manifest)
        try fm.removeItem(at: manifest)
        try fm.createDirectory(at: manifest, withIntermediateDirectories: false)

        try stage(replacement, in: store, bytes: Data([2]))
        try stage(newRecord, in: store, bytes: Data([3]))
        let failedReplacement = XCTestExpectation(description: "Replacement fails to commit")
        let failedAdd = XCTestExpectation(description: "New record fails to commit")
        let failedRemoval = XCTestExpectation(description: "Removal fails to commit")
        store.add(replacement) { success in
            XCTAssertFalse(success)
            XCTAssertEqual(store.records, [original])
            failedReplacement.fulfill()
        }
        store.add(newRecord) { success in
            XCTAssertFalse(success)
            XCTAssertNil(store.record(for: newRecord.bvid))
            failedAdd.fulfill()
        }
        store.remove(bvid: original.bvid) { success in
            XCTAssertFalse(success)
            failedRemoval.fulfill()
        }
        let outcome = await XCTWaiter.fulfillment(
            of: [failedReplacement, failedAdd, failedRemoval], timeout: 5, enforceOrder: true
        )
        XCTAssertEqual(outcome, .completed)

        XCTAssertEqual(store.records, [original])
        let video = store.readyDirectory(for: original.bvid).appendingPathComponent("video.mp4")
        XCTAssertEqual(try Data(contentsOf: video), originalBytes)
        XCTAssertFalse(fm.fileExists(atPath: store.readyDirectory(for: newRecord.bvid).path))
        try fm.removeItem(at: manifest)
        try originalManifest.write(to: manifest)
        XCTAssertEqual(DownloadStore(rootURL: root).records, [original])
    }

    func testDownloadUpdatesPublishTransferFailuresAndCancellation() {
        let bvid = "selected"
        var states: [VideoDownloadState] = []
        let observation = VideoDownloadState.updates(for: bvid, records: $records, transfers: $transfers)
            .sink { states.append($0) }
        defer { observation.cancel() }

        transfers[bvid] = .downloading(progress: 0.5)
        transfers["other"] = .downloading(progress: 0.75)
        transfers[bvid] = nil
        transfers[bvid] = .downloading(progress: 0.25)
        transfers[bvid] = .failed(message: "Offline")
        XCTAssertEqual(states, [
            .notDownloaded, .downloading(progress: 0.5), .notDownloaded,
            .downloading(progress: 0.25), .failed(message: "Offline")
        ])
    }

    func testDownloadUpdatesKeepShowingSavedRecordWhenTransferIsCleared() {
        let record = makeRecord(bvid: "selected")
        var states: [VideoDownloadState] = []
        let observation = VideoDownloadState.updates(for: record.bvid, records: $records, transfers: $transfers)
            .sink { states.append($0) }
        defer { observation.cancel() }

        transfers[record.bvid] = .downloading(progress: 1)
        records = [record]
        transfers[record.bvid] = nil
        records = []
        XCTAssertEqual(states, [
            .notDownloaded, .downloading(progress: 1), .downloaded(record: record), .notDownloaded
        ])
    }

    private func temporaryStoreRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func stage(_ record: DownloadRecord, in store: DownloadStore, bytes: Data) throws {
        let staging = store.inProgressDirectory(for: record.bvid)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try bytes.write(to: staging.appendingPathComponent("video.mp4"))
    }

    private func makeRecord(bvid: String, date: TimeInterval = 0) -> DownloadRecord {
        let url = URL(string: "https://example.invalid/segment")!
        let track = BiliDashSource.Track(
            baseURL: url, backupURLs: [], codecs: "avc1.4D400A", bandwidth: 500_000,
            mimeType: "video/mp4", initializationRange: .init(offset: 0, length: 64),
            indexRange: nil, mediaStartOffset: 64, totalDuration: 1, width: 160, height: 90, qualityId: nil
        )
        return DownloadRecord(
            bvid: bvid, aid: 0, cid: 0, title: "Offline test", ownerName: "", coverURL: nil,
            duration: 1, dash: BiliDashSource(video: track, audio: nil), referer: url,
            downloadedAt: Date(timeIntervalSince1970: date), sizeBytes: 64
        )
    }
}
