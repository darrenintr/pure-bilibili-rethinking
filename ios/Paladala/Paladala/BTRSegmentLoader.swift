import Foundation
import Synchronization

/// Snapshotted under the playback lock so a sort never sees changing scores.
struct BTRTrackState {
    var adaptive = BTRAdaptiveLimit()
    var failedSegments: Set<Int> = []
    private var speeds: [URL: Double] = [:]

    mutating func record(url: URL, bytes: Int, elapsedMs: Int) {
        guard bytes > 0, elapsedMs > 0 else { return }
        let sample = Double(bytes) * 1000 / Double(elapsedMs)
        speeds[url] = speeds[url].map { $0 * 0.6 + sample * 0.4 } ?? sample
    }

    mutating func failed(url: URL) {
        speeds[url] = 0
    }

    /// Start on the mirror that validated the SIDX. After we have samples,
    /// give the fastest mirror the first piece and every other piece, keeping
    /// the others in rotation to measure changes in network conditions.
    func mirrors(active: URL, track: BiliDashSource.Track) -> BTRMirrors {
        var seen = Set<URL>()
        let candidates = ([active, track.baseURL] + track.backupURLs).filter { seen.insert($0).inserted }
        let ranked = candidates.sorted { (speeds[$0] ?? 300_000) > (speeds[$1] ?? 300_000) }
        let healthy = ranked.filter { speeds[$0] != 0 }
        return BTRMirrors(urls: ranked, preferredCount: max(1, healthy.count), measured: !speeds.isEmpty)
    }
}

struct BTRMirrors: Sendable {
    let urls: [URL]
    let preferredCount: Int
    let measured: Bool

    func order(for index: Int) -> [URL] {
        guard urls.count > 1 else { return urls }
        let offset = measured && index.isMultiple(of: 2) ? 0
            : (measured ? (index + 1) / 2 : index) % preferredCount
        guard offset > 0 else { return urls }
        // Keep demoted mirrors last, available only for recovery.
        return [urls[offset]] + urls[..<offset] + urls.dropFirst(offset + 1)
    }
}

/// Rescue requests share the same per-segment budget as normal ranges.
private final class BTRSlots: Sendable {
    private let available: Mutex<Int>

    init(_ limit: Int) { available = Mutex(limit) }

    func reserve() -> Bool {
        available.withLock { count in
            guard count > 0 else { return false }
            count -= 1
            return true
        }
    }

    func release() { available.withLock { $0 += 1 } }
}

extension BTRSegmentPlan {
    typealias Fetch = @Sendable (URL, Range<Int64>) async throws -> Data

    /// Limit look-ahead as well as concurrency. If an early piece stalls,
    /// later pieces cannot buffer an entire large fragment in memory.
    func stream(
        mirrors: BTRMirrors,
        fetch: @escaping Fetch,
        write: (Data) async throws -> Void
    ) async throws {
        let slots = BTRSlots(connections)
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var pending: [Int: Data] = [:]
            var nextRequest = 0
            var nextWrite = 0
            while nextWrite < chunks.count {
                try Task.checkCancellation()
                while nextRequest < min(chunks.count, nextWrite + 2 * connections), slots.reserve() {
                    let index = nextRequest
                    let range = chunks[index]
                    nextRequest += 1
                    group.addTask {
                        defer { slots.release() }
                        let data = try await Self.load(
                            range, from: mirrors.order(for: index), slots: slots, fetch: fetch
                        )
                        return (index, data)
                    }
                }
                guard let (index, data) = try await group.next() else { throw URLError(.badServerResponse) }
                pending[index] = data
                while let ordered = pending.removeValue(forKey: nextWrite) {
                    try Task.checkCancellation()
                    try await write(ordered)
                    nextWrite += 1
                }
            }
        }
    }

    /// Start a backup only for a slow request with a spare slot. A hard
    /// failure tries the next mirror immediately without waiting for a timer.
    private static func load(
        _ range: Range<Int64>, from urls: [URL], slots: BTRSlots, fetch: @escaping Fetch
    ) async throws -> Data {
        try Task.checkCancellation()
        guard let primary = urls.first else { throw URLError(.badURL) }
        if urls.count == 1 { return try await fetch(primary, range) }

        return try await withThrowingTaskGroup(of: Data?.self) { race in
            defer { race.cancelAll() }
            race.addTask { try await fetch(primary, range) }
            race.addTask { try await Task.sleep(for: .milliseconds(700)); return nil }
            var next = 1
            var active = 1
            while let result = await race.nextResult() {
                try Task.checkCancellation()
                switch result {
                case .success(.some(let data)):
                    return data
                case .success(nil):
                    guard next < urls.count else { continue }
                    guard slots.reserve() else {
                        race.addTask { try await Task.sleep(for: .milliseconds(100)); return nil }
                        continue
                    }
                    let backup = urls[next]
                    next += 1
                    active += 1
                    race.addTask {
                        defer { slots.release() }
                        return try await fetch(backup, range)
                    }
                case .failure(let error):
                    active -= 1
                    if active > 0 { continue }
                    guard next < urls.count else { throw error }
                    let retry = urls[next]
                    next += 1
                    active = 1
                    race.addTask { try await fetch(retry, range) }
                }
            }
            throw URLError(.badServerResponse)
        }
    }
}

/// One task per piece on the proxy's shared session. Refuse an ignored Range
/// before receiving the body: data(for:) could otherwise buffer a whole video
/// once for every parallel request. The session uses a serial delegate queue.
final class BTRRangeTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let range: Range<Int64>
    private let fileSize: Int64?
    private let completion: CheckedContinuation<Data, Error>
    private var body = Data()
    private var failure: Error?

    private init(range: Range<Int64>, fileSize: Int64?, completion: CheckedContinuation<Data, Error>) {
        self.range = range
        self.fileSize = fileSize
        self.completion = completion
    }

    static func fetch(
        _ request: URLRequest, range: Range<Int64>, fileSize: Int64?, session: URLSession
    ) async throws -> Data {
        let running = Mutex<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { completion in
                let task = session.dataTask(with: request)
                task.delegate = BTRRangeTransfer(range: range, fileSize: fileSize, completion: completion)
                running.withLock { $0 = task }
                // Cover cancellation between the initial check and registration.
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            running.withLock { $0 }?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            let metadata = try LocalHLSProxyServer.validatedDirectRange(response, requested: range)
            guard metadata.range == range, fileSize == nil || fileSize == metadata.fileSize else {
                throw URLError(.badServerResponse)
            }
            body.reserveCapacity(range.count)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard data.count <= range.count - body.count else {
            failure = URLError(.dataLengthExceedsMaximum)
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let reason = failure ?? error {
            completion.resume(throwing: reason)
        } else if body.count != range.count {
            completion.resume(throwing: URLError(.badServerResponse))
        } else {
            completion.resume(returning: body)
        }
    }
}
