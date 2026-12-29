import Combine
import Foundation

/// Persistent, on-disk record of every video the user has
/// downloaded.  The store is the single source of truth for
/// the "下载" tab; it does *not* own the bytes themselves —
/// those live under
/// `Caches/Paladala/Downloads/ready/{bvid}/`, and the store
/// points to them.
///
/// Concurrency model
/// -----------------
///
/// `DownloadStore` is a `@MainActor` `ObservableObject` —
/// SwiftUI views can observe `records` directly. Initial hydration
/// is synchronous. Mutations run on a background queue and
/// publish only after the atomic manifest write succeeds.
///
/// Storage location
/// ----------------
///
/// `Caches/` rather than `Documents/` — iOS may purge
/// `Caches/` under storage pressure, but the user's downloads
/// are re-derivable from the B 站 CDN so the trade-off is
/// correct.  `Documents/` would block iCloud backup of the
/// app, which we do not want for 70 MB video files.
@MainActor
final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()

    /// All currently-downloaded records, ordered by
    /// `downloadedAt` descending (newest first).  SwiftUI
    /// views observe this and re-render when it changes.
    @Published private(set) var records: [DownloadRecord] = []

    /// Root of every download-related file the store owns.
    /// `Caches/Paladala/Downloads/` — `manifest.json` lives at
    /// the root, with two child directories:
    ///   - `in_progress/` — attempt staging, never read by the player
    ///   - `ready/{bvid}/`       — atomic-swap destination
    /// Marked `nonisolated` so `DownloadManager`'s URLSession
    /// delegate (which runs on a non-MainActor queue) can
    /// compute the staging path without an actor hop.  The
    /// static values are derived from `Caches` and never
    /// change after process start, so concurrency is trivial.
    nonisolated static let rootURL: URL = {
        let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask
        ).first!
        return caches
            .appendingPathComponent("Paladala", isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
    }()

    nonisolated static let inProgressURL: URL = rootURL
        .appendingPathComponent("in_progress", isDirectory: true)
    nonisolated static let readyURL: URL = rootURL
        .appendingPathComponent("ready", isDirectory: true)
    nonisolated static let manifestURL: URL = rootURL
        .appendingPathComponent("manifest.json")

    /// Serializes migration and writes to the manifest and download directories.
    private let ioQueue = DispatchQueue(
        label: "Paladala.DownloadStore.io",
        qos: .userInitiated
    )
    nonisolated private let storageRoot: URL
    private var lastMutation: Task<Void, Never>?

    init(rootURL: URL = DownloadStore.rootURL) {
        self.storageRoot = rootURL

        // Hydrate the in-memory record list before the
        // singleton first becomes visible to callers.
        // `DownloadStore` is `@MainActor`-isolated, so `init()`
        // runs on the main actor the first time `.shared` is
        // touched — synchronously, with no async hop.
        //
        // The manifest is tiny (~200 bytes per record); even
        // hundreds of records decode in <5 ms on cold cache,
        // which is acceptable as launch work.
        self.records = hydrateFromDiskSync()
        migrateLegacyLayouts()
    }

    /// One-shot migration for downloads made before the merge
    /// step worked: any record that still has the legacy
    /// 4-file layout (`{video,audio}.{init,media}`) but no
    /// merged `video.mp4` gets merged in place. Runs on
    /// `ioQueue` — the byte-copy of a few hundred MB must not
    /// sit on the main actor during launch. Idempotent: the
    /// merge itself skips tracks whose output already exists.
    private func migrateLegacyLayouts() {
        let snapshot = records
        ioQueue.async {
            for record in snapshot {
                let directory = self.readyDirectory(for: record.bvid)
                let fm = FileManager.default
                let mergedVideo = directory.appendingPathComponent("video.mp4")
                guard !fm.fileExists(atPath: mergedVideo.path) else { continue }
                let legacyVideoInit = directory.appendingPathComponent("video.init")
                guard fm.fileExists(atPath: legacyVideoInit.path) else { continue }
                let result = DownloadManager.mergeSegmentsIntoMp4(
                    staging: directory,
                    hasAudio: record.dash.audio != nil
                )
                diagLog(.download, "legacy layout migration",
                        details: [
                            "bvid": record.bvid,
                            "merged": result.ok,
                            "video_bytes": result.videoBytes,
                            "audio_bytes": result.audioBytes
                        ])
            }
        }
    }

    // MARK: lifecycle

    /// Create the directory layout and hydrate records during initialization.
    ///
    /// Path-storage note: the on-disk directory
    /// (`Caches/Paladala/Downloads/ready/{bvid}/`) is *never*
    /// persisted in `manifest.json` — the manifest holds only
    /// `bvid` + metadata, and the directory URL is
    /// recomputed from `bvid` on every read via
    /// `readyDirectory(for:)`.  iOS may rotate the sandbox
    /// container UUID between launches (Build 126's
    /// 443D6288-… became Build 127's 579E46FD-…, for
    /// example), so persisting any absolute path would
    /// silently rot on the next build.
    private func hydrateFromDiskSync() -> [DownloadRecord] {
        do {
            try FileManager.default.createDirectory(
                at: storageRoot,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: inProgressDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: readyDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            bpLog("DownloadStore could not create dirs: \(error)")
        }
        let onDisk: [DownloadRecord]
        do {
            let data = try Data(contentsOf: manifestFile)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            onDisk = try decoder.decode([DownloadRecord].self, from: data)
        } catch {
            // File missing is the common case on first
            // launch — not an error.  Any other read
            // failure falls back to "empty" so the user
            // can still use the app; a fresh manifest is
            // written on the next mutation.
            onDisk = []
        }
        // We deliberately do NOT prune manifest entries whose
        // on-disk bytes have been lost (Caches purge, sandbox
        // rotate, etc.).  Silently dropping the record was the
        // root cause of the "downloaded video can't open"
        // user-visible regression: the user saw a download
        // succeed, the next launch showed the record gone, and
        // they could not tell whether to re-download or trust
        // the existing files.  Instead, we keep the manifest
        // entry and surface a `hasCompleteLocalBytes: false`
        // state to the UI via `verifyLocalBytes(for:)`, so the
        // player can fall back to the online path and the
        // Downloads screen can offer "重新下载".  A single
        // audit line per launch makes the discrepancy visible
        // in the diagnostic report.
        let missing = onDisk.filter { record in
            !hasCompleteLocalBytes(for: record)
        }
        if !missing.isEmpty {
            let missingBvids = missing.map { $0.bvid }
            bpLog("DownloadStore hydrate: \(missing.count) record(s) have no on-disk bytes (Caches purge?). bvids=\(missingBvids)")
            diagLog(.download, "DownloadStore hydrate missing bytes",
                    details: [
                        "missingCount": missing.count,
                        "bvids": missingBvids.joined(separator: ",")
                    ])
        }
        return onDisk
            .sorted { $0.downloadedAt > $1.downloadedAt }
    }

    /// Returns `true` only when every track implied by the
    /// manifest still has its on-disk bytes.  Two layouts are
    /// recognised:
    ///
    ///   1. **Merged** (`video.mp4` + optional `audio.mp4`) —
    ///      the canonical layout the download manager writes
    ///      from commit `85971957e+merge` onward.  A single
    ///      self-contained mp4 per track is easier to
    ///      integrity-check and eliminates the upstream-
    ///      offset byte-range math the old layout required.
    ///   2. **Legacy 4-file** (`{video,audio}.{init,media}`) —
    ///      kept so existing downloads made before the merge
    ///      step still play.  When both layouts exist, the
    ///      merged files win.
    ///
    /// iOS may purge `Caches/` under storage pressure; when
    /// that happens we do not want to keep surfacing a
    /// manifest entry that can never play.
    /// Pure read against the on-disk layout — does not touch
    /// the singleton's mutable state.  Marked `nonisolated`
    /// so the `DownloadStore.ioQueue` worker (a non-MainActor
    /// `DispatchQueue`) can call it during the post-move
    /// integrity check without an actor hop.
    nonisolated func hasCompleteLocalBytes(for record: DownloadRecord) -> Bool {
        let directory = readyDirectory(for: record.bvid)
        let fm = FileManager.default
        let videoMerged = directory.appendingPathComponent("video.mp4")
        let audioMerged = directory.appendingPathComponent("audio.mp4")
        let hasMerged = fm.fileExists(atPath: videoMerged.path)
            && (record.dash.audio == nil
                || fm.fileExists(atPath: audioMerged.path))
        if hasMerged {
            return true
        }
        // Legacy fallback: keep older downloads playable.
        func hasBothFiles(_ trackName: String) -> Bool {
            let initURL = directory.appendingPathComponent("\(trackName).init")
            let mediaURL = directory.appendingPathComponent("\(trackName).media")
            return fm.fileExists(atPath: initURL.path) &&
                   fm.fileExists(atPath: mediaURL.path)
        }
        guard hasBothFiles("video") else { return false }
        if record.dash.audio != nil, !hasBothFiles("audio") {
            return false
        }
        return true
    }

    /// Both Downloads and ordinary detail routes can open a completed
    /// MP4 after the original init/media files have been removed.
    func localPlayback(for record: DownloadRecord) -> BiliPlayback? {
        guard hasCompleteLocalBytes(for: record) else { return nil }
        let merged = mergedFileURLs(for: record.bvid)
        let canPlayMerged = merged.video != nil && (record.dash.audio == nil || merged.audio != nil)
        return BiliPlayback(
            dash: record.dash, fallbackURL: nil, referer: record.referer,
            localContext: LocalPlaybackContext(
                directory: readyDirectory(for: record.bvid),
                mergedVideo: canPlayMerged ? merged.video : nil,
                mergedAudio: canPlayMerged ? merged.audio : nil
            )
        )
    }

    /// Returns the URLs of the merged mp4 files for `bvid`, or
    /// `nil` for the video slot when the merge has not run.
    /// Used by `VideoDetailViewModel` to populate
    /// `LocalPlaybackContext.mergedVideo` / `.mergedAudio` so
    /// `AVPlayerController` can take the fast direct-file path
    /// and skip the local HLS proxy entirely.
    ///
    /// Returned video URL is `nil` (rather than a non-existent
    /// URL) when the merge failed or has not yet completed —
    /// callers check `nil` first to choose between the proxy
    /// path and the direct-file path.
    func mergedFileURLs(for bvid: String) -> (video: URL?, audio: URL?) {
        let directory = readyDirectory(for: bvid)
        let fm = FileManager.default
        let videoURL = directory.appendingPathComponent("video.mp4")
        let audioURL = directory.appendingPathComponent("audio.mp4")
        let video = fm.fileExists(atPath: videoURL.path) ? videoURL : nil
        let audio = fm.fileExists(atPath: audioURL.path) ? audioURL : nil
        return (video, audio)
    }

    // MARK: directory helpers

    nonisolated private var readyDirectory: URL {
        storageRoot.appendingPathComponent("ready", isDirectory: true)
    }

    nonisolated private var inProgressDirectory: URL {
        storageRoot.appendingPathComponent("in_progress", isDirectory: true)
    }

    nonisolated private var manifestFile: URL {
        storageRoot.appendingPathComponent("manifest.json")
    }

    nonisolated func readyDirectory(for bvid: String) -> URL {
        readyDirectory.appendingPathComponent(bvid, isDirectory: true)
    }

    nonisolated func inProgressDirectory(for bvid: String) -> URL {
        inProgressDirectory.appendingPathComponent(bvid, isDirectory: true)
    }

    // MARK: mutation

    /// Promote staging and publish the record after the manifest is committed.
    func add(
        _ record: DownloadRecord,
        stagingDirectory: URL? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let staging = stagingDirectory ?? inProgressDirectory(for: record.bvid)
        enqueueMutation(completion: completion) { snapshot in
            var updated = snapshot.filter { $0.bvid != record.bvid }
            updated.append(record)
            updated.sort { $0.downloadedAt > $1.downloadedAt }
            do {
                try self.updateReadyDirectory(for: record.bvid, staging: staging) { destination in
                    guard self.hasCompleteLocalBytes(for: record) else {
                        throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: destination.path])
                    }
                    try self.persist(updated)
                }
                diagLog(.download, "DownloadStore download committed", details: ["bvid": record.bvid])
                return updated
            } catch {
                try? FileManager.default.removeItem(at: staging)
                diagLog(.download, "DownloadStore add failed",
                        details: ["bvid": record.bvid, "error": "\(error)"])
                bpLog("DownloadStore add failed: \(error)")
                return nil
            }
        }
    }

    /// Remove a saved download and its ready directory.
    func remove(bvid: String, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        enqueueMutation(completion: completion) { snapshot in
            let updated = snapshot.filter { $0.bvid != bvid }
            guard updated.count != snapshot.count else { return nil }
            do {
                try self.updateReadyDirectory(for: bvid, staging: nil) { _ in
                    try self.persist(updated)
                }
                return updated
            } catch {
                diagLog(.download, "DownloadStore remove failed",
                        details: ["bvid": bvid, "error": "\(error)"])
                bpLog("DownloadStore remove failed: \(error)")
                return nil
            }
        }
    }

    /// Look up a record by `bvid`.  Used by
    /// `PlayerController` to wire `BiliPlayback.localContext`
    /// when the user opens a downloaded video.
    func record(for bvid: String) -> DownloadRecord? {
        records.first { $0.bvid == bvid }
    }

    /// Confirm that the on-disk bytes for `record` are still
    /// present.  Returns `true` when both the video and (if
    /// present) the audio track's init / media files exist on
    /// disk.  Used by the player before opening a downloaded
    /// video so it can fall back to the online path when the
    /// manifest says "downloaded" but the bytes have been
    /// purged (most commonly by iOS reclaiming `Caches/`
    /// under storage pressure).  Without this check the
    /// player would call `LocalHLSProxyServer.serveLocal(...)`
    /// and get a 404 from the local proxy, which the user
    /// perceives as a "video cannot open" regression.
    func verifyLocalBytes(for record: DownloadRecord) -> Bool {
        hasCompleteLocalBytes(for: record)
    }

    // MARK: internal mutation

    /// A later mutation takes its snapshot after the previous one publishes.
    private func enqueueMutation(
        completion: (@MainActor @Sendable (Bool) -> Void)?,
        _ mutation: @escaping @Sendable ([DownloadRecord]) -> [DownloadRecord]?
    ) {
        let previous = lastMutation
        lastMutation = Task {
            await previous?.value
            let snapshot = records
            let updated = await withCheckedContinuation { continuation in
                ioQueue.async {
                    continuation.resume(returning: mutation(snapshot))
                }
            }
            if let updated {
                records = updated
            }
            completion?(updated != nil)
        }
    }

    /// Set aside existing bytes until the corresponding manifest change commits.
    nonisolated private func updateReadyDirectory(
        for bvid: String,
        staging: URL?,
        commit: (URL) throws -> Void
    ) throws {
        let fm = FileManager.default
        let destination = readyDirectory(for: bvid)
        let backup = readyDirectory.appendingPathComponent(".rollback-\(UUID().uuidString)", isDirectory: true)
        let hadPrevious = fm.fileExists(atPath: destination.path)
        if hadPrevious {
            try fm.moveItem(at: destination, to: backup)
        }

        var promoted = false
        do {
            if let staging {
                try fm.moveItem(at: staging, to: destination)
                promoted = true
            }
            try commit(destination)
        } catch {
            do {
                if promoted, fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                if hadPrevious {
                    try fm.moveItem(at: backup, to: destination)
                }
            } catch {
                bpLog("DownloadStore rollback failed for \(bvid): \(error)")
            }
            throw error
        }
        if hadPrevious {
            try? fm.removeItem(at: backup)
        }
    }

    nonisolated private func persist(_ records: [DownloadRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(records)
        try data.write(to: manifestFile, options: .atomic)
    }
}
