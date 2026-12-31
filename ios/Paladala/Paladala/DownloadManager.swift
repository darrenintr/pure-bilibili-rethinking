import Combine
import Foundation
import UserNotifications

/// Owns the foreground URLSession used for ranged DASH downloads.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    /// Background session identifier.  Stable across launches
    /// so the system can match a resumed task to the right
    /// session on app relaunch.
    static let sessionIdentifier = "com.dt.paladala.download"

    /// Per-bvid transfer state for the UI. Saved downloads live in DownloadStore.
    @Published private(set) var stateByBvid: [String: VideoDownloadState] = [:]

    /// Completion handler stashed by the app delegate.  The
    /// background session calls it once *all* of its
    /// delegate events have been delivered, so the OS knows
    /// it can suspend the app again.
    fileprivate var backgroundCompletionHandler: (() -> Void)?

    private var session: URLSession?
    private var segments = DownloadSegmentRegistry()
    private nonisolated static let stagingQueue = DispatchQueue(
        label: "Paladala.DownloadManager.staging", qos: .utility
    )

    /// Pending-download metadata keyed by `bvid`.  Populated
    /// in `start(video:playback:)` and consumed in
    /// `completeAllSegments(bvid:)` to build the
    /// `DownloadRecord` that gets handed to `DownloadStore`.
    /// Without this stash the manager has no way to recover
    /// the title / owner / cover / aid / cid / dash that the
    /// `DownloadRecord` needs — the delegate callback only
    /// carries the URL, not the metadata.
    private struct PendingDownload {
        let video: BiliVideo
        let playback: BiliPlayback
        let attemptID: UUID
        let staging: URL
        var expectedSegments: Int
        var completedSegments: Int = 0
        var probe: Task<Void, Never>?
        var assembly: Task<PreparedDownload?, Never>?
        var isPromoting = false
        var retriedSegments: Set<String> = []
    }
    private var pendingByBvid: [String: PendingDownload] = [:]

    private override init() {
        super.init()
    }

    /// Foreground transfers cannot resume after the process exits. Capture
    /// the paths before the first new attempt can create its staging directory.
    nonisolated static func scheduleAbandonedStagingCleanup() {
        stagingQueue.async {
            let abandoned = abandonedStagingDirectories(in: DownloadStore.inProgressURL)
            guard !abandoned.isEmpty else { return }
            Task.detached(priority: .utility) {
                for url in abandoned { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    nonisolated static func abandonedStagingDirectories(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        return entries.filter { url in
            let name = url.lastPathComponent
            let isAttempt = name.dropLast(36).last == "-" && UUID(uuidString: String(name.suffix(36))) != nil
            // Older builds used the bare BVID as the staging directory.
            let isLegacy = name.hasPrefix("BV") && name.count == 12 && name.allSatisfy { $0.isLetter || $0.isNumber }
            guard isAttempt || isLegacy else { return false }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private func startSessionIfNeeded() {
        guard session == nil else { return }
        // The background-session daemon rejects the byte-range requests
        // required by this CDN. Foreground tasks use the app's background
        // grace period when the user switches away.
        let configuration = URLSessionConfiguration.default
        configuration.allowsCellularAccess = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "Paladala.DownloadManager.delegate"
        let session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: queue
        )
        self.session = session
    }

    /// Forward the app delegate's completion handler to the
    /// session.  Called from
    /// `PaladalaAppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func attachBackgroundCompletionHandler(
        _ handler: @escaping () -> Void
    ) {
        backgroundCompletionHandler = handler
    }

    /// Request notification permission lazily — only when the
    /// user actually starts a download, never at first launch.
    static func requestNotificationPermissionIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    /// Post a system notification for a finished or failed download.
    static func postDownloadNotification(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: public API

    /// Start a fresh download or retry a failed one.
    func start(video: BiliVideo, playback: BiliPlayback) {
        guard let dash = playback.dash else { return }
        let bvid = video.id
        guard stateByBvid[bvid]?.isDownloading != true else { return }
        // Already saved: smart-download batch actions can re-offer
        // a completed video before the list refreshes.
        guard !DownloadStore.shared.records.contains(where: { $0.bvid == bvid }) else { return }
        Self.requestNotificationPermissionIfNeeded()
        // VOD with audio = 4 segments (video.init, video.media,
        // audio.init, audio.media).  If for some reason the
        // playurl response did not include an audio track we
        // drop to 2 segments (video-only).  We never mix
        // the two — once `expectedSegments` is set the
        // completion check is fixed.
        // init(1) + media parts; part count resolved after probe,
        // expectedSegments is corrected in probeAndScheduleMediaParts.
        let expected = 2 + (dash.audio == nil ? 0 : 2)
        diagLog(.download, "start",
                details: [
                    "bvid": bvid,
                    "title": video.title,
                    "expected_segments": expected,
                    "video_init_range":
                        "\(dash.video.initializationRange.offset)-\(dash.video.initializationRange.endOffset)",
                    "video_media_start": dash.video.mediaStartOffset,
                    "audio_present": dash.audio != nil,
                    "audio_init_range": dash.audio.map {
                        "\($0.initializationRange.offset)-\($0.initializationRange.endOffset)"
                    } ?? "n/a",
                    "audio_media_start": dash.audio?.mediaStartOffset ?? 0
                ])
        stateByBvid[bvid] = .downloading(progress: 0)
        Analytics.log("download_start", [
            "bvid": bvid,
            "title": video.title,
            "expected_segments": expected
        ])
        Analytics.breadcrumb("DOWN", "download_start \(bvid)")
        let attemptID = UUID()
        let staging = DownloadStore.inProgressURL.appendingPathComponent(
            "\(bvid)-\(attemptID.uuidString)", isDirectory: true
        )
        do {
            // Wait for the launch snapshot only. Removing the captured
            // paths can run independently of this new attempt.
            try Self.stagingQueue.sync {
                let files = FileManager.default
                try files.createDirectory(at: DownloadStore.inProgressURL, withIntermediateDirectories: true)
                try files.createDirectory(at: staging, withIntermediateDirectories: false)
            }
        } catch {
            bpLog("DownloadManager could not create staging: \(error)")
            diagLog(.download, "staging dir create failed",
                    details: ["bvid": bvid, "error": "\(error)"])
            stateByBvid[bvid] = .failed(message: "staging dir")
            return
        }
        startSessionIfNeeded()
        pendingByBvid[bvid] = PendingDownload(
            video: video,
            playback: playback,
            attemptID: attemptID,
            staging: staging,
            expectedSegments: expected
        )
        // Probe each track's media length (one tiny ranged
        // request), then split the media body into N parallel
        // bounded parts — bilibili's CDN throttles per connection,
        // so parallel parts multiply throughput just like the
        // playback prefetcher.  Falls back to a single open-ended
        // task when the probe fails.
        let tracks: [BiliDashSource.Track] =
            [dash.video] + (dash.audio.map { [$0] } ?? [])
        for track in tracks {
            scheduleSegment(
                track: track,
                kind: .initSection,
                bvid: bvid
            )
        }
        pendingByBvid[bvid]?.probe = Task {
            await probeAndScheduleMediaParts(tracks: tracks, bvid: bvid, attemptID: attemptID)
        }
        diagLog(.download, "scheduled all segments",
                details: ["bvid": bvid, "count": expected])
    }

    func cancel(bvid: String) {
        guard pendingByBvid[bvid]?.isPromoting == false else { return }
        discardAttempt(bvid: bvid)
        stateByBvid[bvid] = nil
    }

    private func discardAttempt(bvid: String) {
        guard let pending = pendingByBvid.removeValue(forKey: bvid) else { return }
        pending.probe?.cancel()
        segments.cancel(bvid: bvid)
        if let assembly = pending.assembly {
            assembly.cancel() // Its completion removes the directory after the writer exits.
        } else {
            try? FileManager.default.removeItem(at: pending.staging)
        }
    }

    // MARK: internal

    /// One segment of a DASH track.  A track is two
    /// segments: the init `ftyp`/`moov` bytes and the media
    /// `mdat` bytes.  We download them as two `Range`
    /// requests.  Cases are deliberately named
    /// `initSection` / `mediaSection` rather than `init` /
    /// `media` because Swift reserves `init` as a
    /// contextual keyword inside a type body.
    fileprivate enum SegmentKind: String {
        case initSection = "init"
        case mediaSection = "media"
    }

    /// Schedule one byte-range request against the upstream
    /// CDN.  Uses `URLSession.downloadTask(with:)` so the
    /// result lands in a temp file we then move to the right
    /// place in the staging directory.
    fileprivate func scheduleSegment(
        track: BiliDashSource.Track,
        kind: SegmentKind,
        bvid: String
    ) {
        guard let session else { return }
        var request = URLRequest(url: track.baseURL)
        request.setValue(
            playbackReferer(bvid: bvid),
            forHTTPHeaderField: "Referer"
        )
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        switch kind {
        case .initSection:
            // Closed range covering the fMP4 init section.
            request.setValue(
                "bytes=\(track.initializationRange.offset)"
                + "-\(track.initializationRange.endOffset)",
                forHTTPHeaderField: "Range"
            )
        case .mediaSection:
            // Open-ended range — CDN returns the bytes from
            // `mediaStartOffset` to EOF.  We use this instead
            // of an explicit end so the response is also
            // correct for tracks where the upstream has
            // added trailing metadata past the playable
            // region.
            request.setValue(
                "bytes=\(track.mediaStartOffset)-",
                forHTTPHeaderField: "Range"
            )
        }
        let task = session.downloadTask(with: request)
        // We tag the task with the bvid + segment kind so
        // the delegate can route the downloaded temp file
        // to the right place in the staging directory.
        // Format: "{bvid}|{video|audio}|{init|media}".
        let kindLabel: String
        switch kind {
        case .initSection: kindLabel = "init"
        case .mediaSection: kindLabel = "media"
        }
        let mediaLabel = (track.mimeType.contains("audio")) ? "audio" : "video"
        task.taskDescription = "\(bvid)|\(mediaLabel)|\(kindLabel)"
        segments.register(task, bvid: bvid)
        diagLog(.download, "scheduled segment",
                details: [
                    "bvid": bvid,
                    "media": mediaLabel,
                    "kind": kindLabel,
                    "url": track.baseURL.absoluteString,
                    "range": request.value(forHTTPHeaderField: "Range") ?? "",
                    "task_id": task.taskIdentifier
                ])
        task.resume()
    }

    /// Resolve the `Referer` for a download.  In v1 we use
    /// the same fallback the proxy uses (`https://www.bilibili.com/`).
    /// Per-video referer is a follow-up — the playurl API
    /// returns it but we have not threaded it through
    /// `BiliVideo` yet.
    /// Number of parallel parts per media track.
    nonisolated static let mediaPartCount = 4

    private func probeAndScheduleMediaParts(
        tracks: [BiliDashSource.Track],
        bvid: String,
        attemptID: UUID
    ) async {
        for track in tracks {
            guard !Task.isCancelled, pendingByBvid[bvid]?.attemptID == attemptID else { return }
            let total = await probeMediaLength(track: track, bvid: bvid)
            guard !Task.isCancelled, pendingByBvid[bvid]?.attemptID == attemptID else { return }

            let ranges = Self.mediaPartRanges(start: track.mediaStartOffset, total: total)
            if ranges.isEmpty {
                scheduleSegment(track: track, kind: .mediaSection, bvid: bvid)
                continue
            }

            pendingByBvid[bvid]?.expectedSegments += ranges.count - 1
            let mediaLabel = track.mimeType.contains("audio") ? "audio" : "video"
            for (index, range) in ranges.enumerated() {
                schedulePart(
                    track: track, bvid: bvid, mediaLabel: mediaLabel,
                    partIndex: index, rangeStart: range.lowerBound, rangeEnd: range.upperBound
                )
            }
        }
        pendingByBvid[bvid]?.probe = nil
    }

    nonisolated static func mediaPartRanges(start: Int64, total: Int64?) -> [ClosedRange<Int64>] {
        guard let total, start >= 0, total > start else { return [] }
        let chunkSize = (total - start - 1) / Int64(mediaPartCount) + 1
        var ranges: [ClosedRange<Int64>] = []
        var cursor = start
        while cursor < total {
            let next = cursor + min(chunkSize, total - cursor)
            ranges.append(cursor...(next - 1))
            cursor = next
        }
        return ranges
    }

    /// One-byte ranged probe; the CDN's Content-Range header
    /// reveals the total file length.
    fileprivate func probeMediaLength(
        track: BiliDashSource.Track,
        bvid: String
    ) async -> Int64? {
        var request = URLRequest(url: track.baseURL)
        request.setValue(playbackReferer(bvid: bvid), forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(
            "bytes=\(track.mediaStartOffset)-\(track.mediaStartOffset)",
            forHTTPHeaderField: "Range"
        )
        request.timeoutInterval = 10
        // An edge ignoring Range may return the entire movie. Read only
        // the response headers and close the byte stream without buffering it.
        guard let (_, response) = try? await URLSession.shared.bytes(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        else { return nil }
        // Format: "bytes START-END/TOTAL"
        guard let slash = contentRange.lastIndex(of: "/") else { return nil }
        return Int64(contentRange[contentRange.index(after: slash)...])
    }

    fileprivate func schedulePart(
        track: BiliDashSource.Track,
        bvid: String,
        mediaLabel: String,
        partIndex: Int,
        rangeStart: Int64,
        rangeEnd: Int64
    ) {
        guard let session else { return }
        var request = URLRequest(url: track.baseURL)
        request.setValue(playbackReferer(bvid: bvid), forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
            + "Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("bytes=\(rangeStart)-\(rangeEnd)", forHTTPHeaderField: "Range")
        let task = session.downloadTask(with: request)
        // 4th field carries the byte range so failover retries can
        // re-issue the exact same part.
        task.taskDescription = "\(bvid)|\(mediaLabel)|part\(partIndex)|\(rangeStart)-\(rangeEnd)"
        segments.register(task, bvid: bvid)
        diagLog(.download, "scheduled media part",
                details: [
                    "bvid": bvid, "media": mediaLabel,
                    "part": partIndex,
                    "range": "\(rangeStart)-\(rangeEnd)",
                    "task_id": task.taskIdentifier
                ])
        task.resume()
    }

    /// Concatenate `label.partK` files (in order) into
    /// `label.media`, then remove the parts.  Returns true when
    /// the assembled file exists afterwards.
    nonisolated static func assemblePartsIfNeeded(staging: URL, label: String) -> Bool {
        let fm = FileManager.default
        let mediaURL = staging.appendingPathComponent("\(label).media")
        if fm.fileExists(atPath: mediaURL.path) { return true }
        var partURLs: [URL] = []
        for index in 0..<mediaPartCount {
            let part = staging.appendingPathComponent("\(label).part\(index)")
            guard fm.fileExists(atPath: part.path) else { break }
            partURLs.append(part)
        }
        guard !partURLs.isEmpty else { return false }
        do {
            _ = try concatenate(partURLs, to: mediaURL, synchronize: false)
        } catch {
            return false
        }
        for part in partURLs { try? fm.removeItem(at: part) }
        return true
    }

    fileprivate func playbackReferer(bvid: String) -> String {
        "https://www.bilibili.com/video/\(bvid)"
    }

    /// Re-schedule one segment download after a transient
    /// failure.  Used by `urlSession(_:task:didCompleteWithError:)`
    /// when its retry budget is not yet exhausted.
    /// The original task is already cancelled (the URLSession
    /// hands us an error on its delegate), so we just queue
    /// a fresh `downloadTask` against the same target.
    fileprivate func retrySegment(
        task: URLSessionTask,
        bvid: String
    ) {
        guard var targetURL = task.originalRequest?.url else { return }
        // CDN failover: the playurl response ships `backupURLs`
        // per track precisely because individual edge hosts
        // rate-limit or reject clients ("Access Denied"). On
        // retry, swap the host to the first backup that differs
        // from the one that just failed.
        if let dash = pendingByBvid[bvid]?.playback.dash {
            let parts = task.taskDescription?.split(separator: "|")
            let mediaLabel = (parts?.count ?? 0) >= 3 ? String(parts![1]) : "video"
            let track = mediaLabel == "audio" ? dash.audio : dash.video
            if let track {
                let candidates = [track.baseURL] + track.backupURLs
                if let next = candidates.first(where: {
                    $0.host != targetURL.host
                }) {
                    diagLog(.download, "failover to backup CDN host",
                            details: [
                                "bvid": bvid,
                                "from": targetURL.host ?? "?",
                                "to": next.host ?? "?"
                            ])
                    targetURL = next
                }
            }
        }
        // Reconstruct the request — `originalRequest` carries
        // the URL + headers we set in `scheduleSegment`.
        var retryRequest = URLRequest(url: targetURL)
        task.originalRequest?.allHTTPHeaderFields?.forEach { k, v in
            retryRequest.setValue(v, forHTTPHeaderField: k)
        }
        guard let session else { return }
        let newTask = session.downloadTask(with: retryRequest)
        // Preserve the same `taskDescription` so the
        // delegate can still route the file into the
        // staging directory under the right name.
        newTask.taskDescription = task.taskDescription
        segments.register(newTask, bvid: bvid)
        newTask.resume()
    }

    /// A CDN may ignore Range and return the entire file with status 200.
    /// Appending such a response as one part corrupts the merged MP4.
    nonisolated static func matchesSegment(
        requested: String, status: Int, contentRange: String, bytes: Int64
    ) -> Bool {
        guard status == 206, bytes > 0, requested.hasPrefix("bytes=") else { return false }
        let bounds = requested.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let actual = LocalHLSProxyServer.parseContentRangeHeader(contentRange)
        guard bounds.count == 2, let start = Int64(bounds[0]), start >= 0,
              actual.start == start, actual.end >= start, actual.end - start == bytes - 1,
              actual.total == -1 || actual.total > actual.end else { return false }
        if bounds[1].isEmpty { return actual.total > 0 && actual.end == actual.total - 1 }
        return Int64(bounds[1]) == actual.end
    }

    nonisolated fileprivate func consumeDownloaded(task: URLSessionDownloadTask, tempURL: URL) {
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return // The completion callback handles HTTP errors.
        }
        guard let response = task.response as? HTTPURLResponse,
              let requested = task.originalRequest?.value(forHTTPHeaderField: "Range"),
              let range = response.value(forHTTPHeaderField: "Content-Range"),
              let size = try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Self.matchesSegment(requested: requested, status: response.statusCode,
                                  contentRange: range, bytes: Int64(size)) else {
            Task { @MainActor in self.segmentFailed(task: task, error: URLError(.badServerResponse)) }
            return
        }
        guard let description = task.taskDescription else { return }
        let parts = description.split(separator: "|")
        guard parts.count >= 3 else { return }
        let filename = "\(parts[1]).\(parts[2])"
        // URLSession reclaims the original file when this callback returns.
        // Only the main actor can move it into the active attempt's staging.
        let handoff = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: tempURL, to: handoff)
        } catch {
            Task { @MainActor in self.segmentFailed(task: task, error: error) }
            return
        }
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: handoff) }
            guard let bvid = self.segments.bvid(for: task.taskIdentifier),
                  var pending = self.pendingByBvid[bvid] else { return }

            let destination = pending.staging.appendingPathComponent(filename)
            do {
                try FileManager.default.moveItem(at: handoff, to: destination)
            } catch {
                self.segmentFailed(task: task, error: error)
                return
            }

            self.segments.remove(taskID: task.taskIdentifier)
            pending.completedSegments += 1
            self.pendingByBvid[bvid] = pending
            let progress = Double(pending.completedSegments) / Double(pending.expectedSegments)
            self.stateByBvid[bvid] = .downloading(progress: progress)
            diagLog(.download, "segment landed",
                    details: ["bvid": bvid, "segment": filename,
                              "completed": pending.completedSegments,
                              "expected": pending.expectedSegments])
            if pending.completedSegments == pending.expectedSegments {
                self.completeAllSegments(bvid: bvid)
            }
        }
    }

    private func segmentFailed(task: URLSessionTask, error: Error) {
        guard let bvid = segments.remove(taskID: task.taskIdentifier),
              let pending = pendingByBvid[bvid] else { return }
        // An exhausted segment invalidates the attempt before other callbacks
        // can retry it or change the state of a subsequent attempt.
        if let segment = task.taskDescription,
           task.originalRequest?.url != nil,
           !pending.retriedSegments.contains(segment),
           (error as? URLError)?.code != .cancelled {
            pendingByBvid[bvid]?.retriedSegments.insert(segment)
            retrySegment(task: task, bvid: bvid)
            return
        }

        failAttempt(bvid: bvid, title: pending.video.title, error: error)
    }

    private func failAttempt(bvid: String, title: String, error: Error) {
        let nsError = error as NSError
        discardAttempt(bvid: bvid)
        stateByBvid[bvid] = .failed(message: nsError.localizedDescription)
        Self.postDownloadNotification(title: "下載失敗", body: title, id: "dl-fail-\(bvid)")
        Analytics.recordError(nsError, context: "download")
        Analytics.log("download_error", ["bvid": bvid, "domain": nsError.domain, "code": nsError.code])
        Analytics.breadcrumb("DOWN", "download_error \(bvid) code=\(nsError.code)")
        diagLog(.download, "download marked failed",
                details: ["bvid": bvid, "message": nsError.localizedDescription])
    }

    private struct PreparedDownload: Sendable {
        let sizeBytes: Int64
        let merged: Bool
    }

    private func completeAllSegments(bvid: String) {
        guard let pending = pendingByBvid[bvid], let dash = pending.playback.dash else { return }
        let staging = pending.staging
        let hasAudio = dash.audio != nil
        let assembly = Task.detached(priority: .utility) {
            Self.prepareDownload(staging: staging, hasAudio: hasAudio)
        }
        pendingByBvid[bvid]?.assembly = assembly
        Task {
            let prepared = await assembly.value
            guard pendingByBvid[bvid]?.attemptID == pending.attemptID else {
                try? FileManager.default.removeItem(at: staging)
                return
            }
            pendingByBvid[bvid]?.assembly = nil
            guard let prepared else {
                failAttempt(bvid: bvid, title: pending.video.title, error: CocoaError(.fileWriteUnknown))
                return
            }
            let record = DownloadRecord(
                bvid: bvid,
                aid: pending.video.aid,
                cid: pending.video.cid,
                title: pending.video.title,
                ownerName: pending.video.ownerName,
                coverURL: pending.video.coverURL,
                duration: pending.video.duration,
                dash: dash,
                referer: pending.playback.referer,
                downloadedAt: Date(),
                sizeBytes: prepared.sizeBytes
            )

            // The store owns the staging directory during the final move and verification.
            pendingByBvid[bvid]?.isPromoting = true
            DownloadStore.shared.add(record, stagingDirectory: staging) { success in
                guard success else {
                    self.failAttempt(bvid: bvid, title: record.title, error: CocoaError(.fileWriteUnknown))
                    return
                }
                self.pendingByBvid[bvid] = nil
                self.stateByBvid[bvid] = nil
                Analytics.log("download_complete", [
                    "bvid": bvid,
                    "title": record.title,
                    "size_bytes": record.sizeBytes,
                    "has_audio": hasAudio,
                    "merged": prepared.merged
                ])
                Analytics.breadcrumb("DOWN", "download_complete \(bvid)")
                Self.postDownloadNotification(title: "下載完成", body: record.title, id: "dl-done-\(bvid)")
            }
        }
    }

    nonisolated private static func prepareDownload(staging: URL, hasAudio: Bool) -> PreparedDownload? {
        let tracks = hasAudio ? ["video", "audio"] : ["video"]
        for track in tracks {
            guard !Task.isCancelled, assemblePartsIfNeeded(staging: staging, label: track) else { return nil }
        }

        let merge = mergeSegmentsIntoMp4(staging: staging, hasAudio: hasAudio)
        guard !Task.isCancelled else { return nil }
        if merge.ok {
            return PreparedDownload(sizeBytes: merge.videoBytes + merge.audioBytes, merged: true)
        }

        let fm = FileManager.default
        var bytes: Int64 = 0
        for track in tracks {
            for suffix in ["init", "media"] {
                let file = staging.appendingPathComponent("\(track).\(suffix)")
                let attributes = try? fm.attributesOfItem(atPath: file.path)
                bytes += attributes?[.size] as? Int64 ?? 0
            }
        }
        return PreparedDownload(sizeBytes: bytes, merged: false)
    }

    // MARK: - segment merge

    /// Result of `mergeSegmentsIntoMp4(...)`.  `ok` is `false`
    /// when any of the input files are missing or the merge
    /// cannot write its output.  `videoBytes` / `audioBytes`
    /// are the on-disk sizes after the merge, used by the
    /// diagnostic log and the manifest's `sizeBytes`.
    struct MergeResult {
        let ok: Bool
        let videoBytes: Int64
        let audioBytes: Int64
    }

    /// Byte-concatenate each track's `init` + `media` files
    /// into a single self-contained `.mp4` inside `staging`.
    /// Idempotent: re-running on a directory that already
    /// has `video.mp4` skips the work for that track.
    ///
    /// Why not `AVAssetExportSession`?  Re-muxing via the
    /// export session re-walks every sample in the source
    /// tracks to rebuild the `moov` sample tables — that
    /// takes 30–60 s for a 200 MB file.  A raw byte-concat
    /// does the same job in <100 ms because `ftyp` + `moov`
    /// is independent of `mdat` in the fMP4 layout, so the
    /// `moov` from the init section describes the `mdat`
    /// in the media section verbatim.  AVPlayer plays
    /// either layout natively.
    ///
    /// Streaming writes (`FileHandle`) keep the peak memory
    /// under 1 MB even for the 500 MB videos the user
    /// occasionally downloads — without that, loading
    /// `video.media` into a `Data` would briefly allocate
    /// 500 MB on the heap.
    /// Internal (not private) so `DownloadStore` can run the
    /// same merge as a migration for downloads made before the
    /// merge step was fixed. `nonisolated`: the merge touches
    /// only the filesystem, and the migration caller runs on the
    /// store's background io queue.
    nonisolated static func mergeSegmentsIntoMp4(
        staging: URL,
        hasAudio: Bool
    ) -> MergeResult {
        let fm = FileManager.default
        var videoBytes: Int64 = 0
        var audioBytes: Int64 = 0
        var allOk = true

        let tracks: [(label: String, initName: String, mediaName: String, mergedName: String)] = [
            ("video", "video.init", "video.media", "video.mp4"),
        ]
        let audioTracks: [(String, String, String, String)] = hasAudio
            ? [("audio", "audio.init", "audio.media", "audio.mp4")]
            : []
        let all = tracks + audioTracks

        for t in all {
            let initURL = staging.appendingPathComponent(t.initName)
            let mediaURL = staging.appendingPathComponent(t.mediaName)
            let mergedURL = staging.appendingPathComponent(t.mergedName)

            // Idempotent: if a previous attempt (or an
            // older download layout) already produced the
            // merged file, keep it.  This matters when
            // `completeAllSegments` runs twice for the same
            // `bvid` (e.g. a single segment retries and the
            // completion counter wraps).
            if fm.fileExists(atPath: mergedURL.path) {
                let size = (try? fm.attributesOfItem(atPath: mergedURL.path))?[.size] as? Int64 ?? 0
                if t.label == "video" { videoBytes = size }
                else if t.label == "audio" { audioBytes = size }
                continue
            }

            guard fm.fileExists(atPath: initURL.path),
                  fm.fileExists(atPath: mediaURL.path) else {
                diagLog(.download, "merge skipped — input files missing",
                        details: [
                            "label": t.label,
                            "init": initURL.lastPathComponent,
                            "media": mediaURL.lastPathComponent,
                            "init_exists": fm.fileExists(atPath: initURL.path),
                            "media_exists": fm.fileExists(atPath: mediaURL.path)
                        ])
                allOk = false
                continue
            }

            do {
                let bytes = try Self.concatenate([initURL, mediaURL], to: mergedURL)
                if t.label == "video" { videoBytes = bytes }
                else if t.label == "audio" { audioBytes = bytes }
                diagLog(.download, "merged track",
                        details: [
                            "label": t.label,
                            "bytes": bytes,
                            "init_bytes": (try? fm.attributesOfItem(atPath: initURL.path))?[.size] as? Int64 ?? 0,
                            "media_bytes": (try? fm.attributesOfItem(atPath: mediaURL.path))?[.size] as? Int64 ?? 0
                        ])
            } catch {
                diagLog(.download, "merge failed",
                        details: [
                            "label": t.label,
                            "error": "\(error)"
                        ])
                allOk = false
            }
        }
        return MergeResult(ok: allOk,
                           videoBytes: videoBytes,
                           audioBytes: audioBytes)
    }

    /// Stream inputs to a temporary sibling before atomically publishing the output.
    nonisolated private static func concatenate(
        _ inputs: [URL],
        to destURL: URL,
        synchronize: Bool = true
    ) throws -> Int64 {
        let fm = FileManager.default
        let tmp = destURL.deletingLastPathComponent()
            .appendingPathComponent("." + destURL.lastPathComponent + ".tmp")
        // Overwrite any half-written leftover from a prior
        // crash.  We only do this for our own `.tmp` so we
        // don't trample a real `video.mp4` if the dest
        // already exists.
        try? fm.removeItem(at: tmp)
        // `FileHandle(forWritingTo:)` does not create the
        // destination — it throws "file does not exist" when the
        // path is missing. Create an empty file first; without
        // this every merge failed at the open call and downloads
        // were stored unmerged (unplayable).
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try FileHandle(forWritingTo: tmp)
        var total: Int64 = 0
        let chunk = 1 << 20  // 1 MiB
        var writeFailed: Error? = nil

        do {
            for input in inputs {
                let reader = try FileHandle(forReadingFrom: input)
                defer { try? reader.close() }
                while true {
                    try Task.checkCancellation()
                    guard let data = try reader.read(upToCount: chunk), !data.isEmpty else { break }
                    try writer.write(contentsOf: data)
                    total += Int64(data.count)
                }
            }
            try Task.checkCancellation()
        } catch {
            writeFailed = error
        }
        // Close the writer whether the copy succeeded or
        // not so the `fsync` below sees a flushed fd.  We
        // swallow close errors because they're a no-op
        // signal at this point — the byte count from the
        // loop above is the source of truth.
        try? writer.close()

        if let writeFailed {
            // Partial output — best-effort cleanup so a
            // retry of the whole download doesn't see a
            // half-written sibling.
            try? fm.removeItem(at: tmp)
            throw writeFailed
        }

        // Sync + atomic rename.  `FileHandle.close()` does
        // not `fsync` the file on iOS; without an explicit
        // sync a power loss between close and rename can
        // leave an empty `video.mp4` behind.  Open the
        // file descriptor directly for the sync call —
        // `FileManager` does not expose `fsync`.
        if synchronize {
            let fd = open(tmp.path, O_RDONLY)
            if fd >= 0 {
                fsync(fd)
                close(fd)
            }
        }
        // If `destURL` already exists from a previous
        // successful merge (e.g. retry path), drop it
        // before rename so the rename doesn't fail with
        // EEXIST on iOS's stricter rename semantics.
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.moveItem(at: tmp, to: destURL)
        return total
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // The temp file at `location` is *only* valid for the
        // duration of this callback — we have to move it
        // synchronously.  Delegate runs on
        // `OperationQueue(name: "Paladala.DownloadManager.delegate")`
        // which is serial.  `consumeDownloaded` is
        // `nonisolated` so it can run on the delegate queue
        // without an actor hop; it internally schedules the
        // state mutation on the main actor.
        self.consumeDownloaded(task: downloadTask, tempURL: location)
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        // HTTP-level failures arrive with `error == nil` — the
        // transport succeeded, the server just said no. B站's
        // CDN edge sometimes answers a segment request with a
        // 403 HTML "Access Denied" page (rate limiting, host
        // grading); treating that as success wrote the error
        // page into `video.media` and produced an unplayable
        // download. Validate the status here and synthesize a
        // transport-style error so the same retry/failover
        // path handles it.
        var error = error
        if error == nil,
           let http = task.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            error = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorBadServerResponse,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "CDN returned HTTP \(http.statusCode)"
                ]
            )
        }
        // No error → the task succeeded.  The corresponding
        // `consumeDownloaded(...)` already moved the bytes
        // and may have promoted the download to `.downloaded`
        // — nothing to do here.
        guard let error else { return }
        Task { @MainActor in self.segmentFailed(task: task, error: error) }
    }

    nonisolated func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession
    ) {
        // All enqueued system events for the background
        // session have been delivered.  Fire the completion
        // handler the app delegate stashed, then drop the
        // reference so the system can suspend us again.
        Task { @MainActor in
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }
}

// MARK: - VideoDownloadState

/// Per-bvid state surfaced to the UI.  Mirrored on
/// `VideoDetailViewModel.downloadState` (commit 11.B2) so
/// the download button can render the right label.
enum VideoDownloadState: Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case downloaded(record: DownloadRecord)
    case failed(message: String)

    /// Read the emitted values. @Published sends them before its backing
    /// property changes, so looking the transfer up again can miss a cancel.
    @MainActor
    static func updates(
        for bvid: String,
        records: Published<[DownloadRecord]>.Publisher = DownloadStore.shared.$records,
        transfers: Published<[String: VideoDownloadState]>.Publisher = DownloadManager.shared.$stateByBvid
    ) -> AnyPublisher<VideoDownloadState, Never> {
        records.map { $0.first { $0.bvid == bvid } }
            .combineLatest(transfers.map { $0[bvid] }.removeDuplicates())
            .map { record, transfer in
                if let record { return .downloaded(record: record) }
                return transfer ?? .notDownloaded
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// `true` while a download is in flight.  Centralised
    /// here so the diagnostic report and any future UI that
    /// wants the "in flight" count doesn't have to repeat
    /// the `if case .downloading` pattern — and so a future
    /// "queued" or "verifying" case only needs a single
    /// switch update.
    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

/// Tracks live tasks by their session identifier, which changes on retry.
struct DownloadSegmentRegistry {
    private struct Segment {
        let bvid: String
        let task: URLSessionDownloadTask
    }

    private var tasks: [Int: Segment] = [:]

    mutating func register(_ task: URLSessionDownloadTask, bvid: String) {
        tasks[task.taskIdentifier] = Segment(bvid: bvid, task: task)
    }

    func bvid(for taskID: Int) -> String? {
        tasks[taskID]?.bvid
    }

    @discardableResult
    mutating func remove(taskID: Int) -> String? {
        tasks.removeValue(forKey: taskID)?.bvid
    }

    mutating func cancel(bvid: String) {
        let identifiers = tasks.compactMap { $0.value.bvid == bvid ? $0.key : nil }
        for id in identifiers {
            tasks.removeValue(forKey: id)?.task.cancel()
        }
    }
}
