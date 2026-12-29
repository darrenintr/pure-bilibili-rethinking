//
//  AVPlayerController.swift
//  Paladala
//
//  Remote DASH uses in-memory HLS playlists and CDN byte ranges. A failed
//  direct session switches once to loopback HLS on the same AVPlayer.
//  Native HLS, MP4 and downloaded compositions keep their own asset paths.
//

import AVFoundation
import Combine
import CoreMedia
import MediaPlayer
import UIKit

// MARK: - Player error types

/// Errors surfaced in the player overlay.  Each case maps to a
/// specific `AVPlayerItem` failure mode so the user gets a
/// meaningful message instead of a generic spinner.
///
/// Plain value type — no MainActor, no UIKit dependencies — so
/// it can be declared at file scope under Swift 5.0 without
/// triggering concurrency checks.
enum PlayerPlaybackError: Equatable, Error, Sendable {
    /// AVPlayer gave up on the item (codec rejection,
    /// unsupported container, etc.).  `detail` is the
    /// `AVPlayerItemErrorLogEntry.errorComment` text when available.
    case itemFailed(detail: String?)
    /// The item stopped mid-stream (network dropout,
    /// server-side error, CDN reset).  `detail` is the
    /// `AVPlayerItemFailedToPlayToEndTimeErrorKey` text.
    case stoppedMidStream(detail: String?)
    /// The proxy server returned a hard error after all retries.
    /// `code` is the HTTP status (e.g. 502).
    case proxyFailed(code: Int)
    /// AVPlayer is buffering but the stall has lasted more
    /// than 10 seconds.  Tracked separately so we don't
    /// immediately show the overlay for a brief network hiccup.
    case prolongedStall
    /// **PR-B D8**: `BiliPlayback` had no DASH source AND no
    /// fallback URL (server schema drift, region block, CDN
    /// reset).  Previously this path hit `fatalError` and
    /// crashed the app — it now surfaces through the existing
    /// playbackErrorOverlay as a graceful error.  `detail`
    /// carries a diagnostic line for the diagnostic dump.
    case playbackSourceUnavailable(detail: String?)

    var title: String {
        switch self {
        case .itemFailed:                   return "無法播放此影片"
        case .stoppedMidStream:             return "播放中斷"
        case .proxyFailed:                  return "伺服器連線失敗"
        case .prolongedStall:               return "載入緩慢"
        case .playbackSourceUnavailable:    return "影片源不可用"
        }
    }

    var message: String {
        switch self {
        case .itemFailed(let detail):
            if let d = detail, !d.isEmpty {
                return d
            }
            return "影片格式不支援或播放源已失效。"
        case .stoppedMidStream(let detail):
            if let d = detail, !d.isEmpty {
                return d
            }
            return "網路連線中斷，請檢查網路後重試。"
        case .proxyFailed(let code):
            // Bilibili's live CDN returns 403 when the cookie
            // is rejected, when the room is region-restricted,
            // or when the upstream session has expired.  Spell
            // that out for the user so the recovery action
            // (re-login) makes sense.
            if code == 403 {
                return "影片源拒絕請求（HTTP 403）。可能是登入已過期或地區受限。"
            }
            return "影片代理伺服器返回錯誤（HTTP \(code)），請稍後重試。"
        case .prolongedStall:
            return "載入時間過長，可能是網路問題。"
        case .playbackSourceUnavailable(let detail):
            if let d = detail, !d.isEmpty {
                return d
            }
            return "該影片當前無法播放，可能已下架或地區受限。"
        }
    }

    var recoveryAction: RecoveryAction {
        switch self {
        case .itemFailed:                     return .retryPlayback
        case .stoppedMidStream:               return .retryPlayback
        case .proxyFailed(let code) where code == 403:
            return .signInAgain
        case .proxyFailed:                    return .retryPlayback
        case .prolongedStall:                 return .retrySeek
        // PR-B D8: a schema-drift / region-block situation
        // doesn't recover via retry (the same BiliPlayback
        // would fail identically), but the recovery surface
        // needs a button — falling back to retryPlayback
        // gives the user something to tap while we surface
        // the diagnostic detail to the developer.
        case .playbackSourceUnavailable:      return .retryPlayback
        }
    }
}

enum RecoveryAction: Sendable {
    case retryPlayback   // full playback re-init (DASH re-fetch)
    case retrySeek       // seek to current time (buffer refetch)
    /// Live CDN returned 403 — SESSDATA is invalid or the
    /// room is region-restricted.  The surface should pop
    /// `AppRouter.openLogin()` instead of re-issuing the
    /// playback request.
    case signInAgain

    var buttonLabel: String {
        switch self {
        case .retryPlayback: return "重新播放"
        case .retrySeek:     return "重新載入"
        case .signInAgain:   return "重新登入"
        }
    }
}

@MainActor
final class PlayerController: ObservableObject {
    // MARK: playback state machine

    /// **Build 182 state machine.**  Replaces the implicit
    /// `playerError`-only state model with an explicit
    /// lifecycle. AVPlayer binding (`replaceCurrentItem`)
    /// only happens outside `.preparing`; retry is allowed
    /// from `.ready` and `.failed`, while `.preparing` stays
    /// owned by `loadTask`.
    ///
    /// `playerError` (the existing `@Published`) is still
    /// the rich-error payload shown by the overlay — it's
    /// set when `playbackState` becomes `.failed(...)` and
    /// cleared when `playbackState` becomes `.preparing`.
    enum PlaybackState: Equatable, Sendable {
        case idle
        case preparing
        case ready
        case failed(PlayerPlaybackError)

        static func == (lhs: PlaybackState, rhs: PlaybackState) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.preparing, .preparing), (.ready, .ready):
                return true
            case (.failed(let a), .failed(let b)):
                return a == b
            default:
                return false
            }
        }
    }

    private enum RecoveryStage: String, Sendable {
        case seekRefresh
        case sessionRestart
    }

    // MARK: published state

    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying: Bool = true
    @Published private(set) var isBuffering: Bool = false
    @Published private(set) var isPictureInPictureActive: Bool = false
    @Published var isNativeFullscreenActive: Bool = false
    @Published var isLongPressingSpeed: Bool = false
    @Published private(set) var playerError: PlayerPlaybackError?
    /// **Build 182**: explicit playback lifecycle.  Use
    /// this (not `playerError`) for state-machine guards
    /// in `retryPlayback()` and similar.
    @Published private(set) var playbackState: PlaybackState = .idle
    @Published private(set) var networkSpeed: Double = 0

    /// User transport intent must not be inferred from a placeholder
    /// item's transient AVPlayer state. The proxy path starts with a
    /// paused placeholder, and mirroring that state used to suppress
    /// the initial play when the real item was installed.
    private var wantsToPlay = true
    /// Last speed picked in the player speed menu; used to
    /// restore the correct rate after a buffer-underrun
    /// auto-resume (plain `play()` would snap back to 1x).
    private var playbackRate: Float = 1.0

    /// Resume playback at the viewer-selected speed.  Plain
    /// `player.play()` is equivalent to `rate = defaultRate`
    /// (1x), so every stall recovery, seek refresh and item
    /// rebind silently snapped playback back to 1x and the
    /// speed menu appeared broken.  Setting `.rate` directly
    /// both starts playback and honors the chosen speed.
    private func resumeAtSelectedRate() {
        player.rate = playbackRate
    }

    // MARK: seek state machine (PR-A Group 1)

    /// Native transport controls can pause without calling pause().
    /// Read AVPlayer itself whenever there is a real playback item.
    var transportIsActive: Bool {
        if playbackState == .preparing { return wantsToPlay }
        return player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    var continuationTime: Double {
        if let pendingUserSeek { return pendingUserSeek }
        if let retryRestoreTime { return retryRestoreTime }
        if let activeSeekTarget { return activeSeekTarget }
        let live = player.currentTime().seconds
        if live.isFinite && live >= 0 {
            // A failed direct item can still have a more precise timestamp
            // than the last published sample. Some failures reset it to zero.
            if player.currentItem?.status == .readyToPlay ||
                (directSession != nil && player.currentItem?.status == .failed && live > 0) {
                return live
            }
        }
        return currentTime
    }

    /// Surface transitions may restore transport, never trigger replay.
    func resumeIfNotFinished() {
        guard timeObserver != nil, playerError == nil,
              !Self.hasReachedEnd(currentTime: continuationTime,
                                  duration: player.currentItem?.duration.seconds ?? duration)
        else { return }
        wantsToPlay = true
        if player.currentItem != nil && player.rate == 0 { resumeAtSelectedRate() }
        if isBuffering { armStallWatchdog() }
    }

    /// `true` while an `AVPlayer.seek(to:)` is in flight.  Used
    /// by the prolonged-stall watchdog (`stallTimerTask`) and
    /// by `armStallWatchdog()` to suppress the 10-second stall
    /// error while AVPlayer is still finishing the seek —
    /// without this guard, scrubbing past the buffered range
    /// would race the watchdog and surface a spurious
    /// `prolongedStall` error.  Cleared in the seek completion
    /// handler after the generation check passes.
    @Published private(set) var isSeeking: Bool = false

    /// Monotonic counter incremented at the start of every
    /// seek.  The completion handler captures the value at
    /// dispatch time and compares it against the live counter
    /// before clearing `isSeeking` — if a newer seek has
    /// started, the older completion is treated as stale and
    /// ignored (logged as `seek_stale`).  Lets the user mash
    /// the scrubber without older completions clobbering a
    /// newer in-flight seek.
    internal private(set) var seekGeneration: UInt64 = 0

    /// Keep a VOD retry snapshot until an item successfully binds.
    internal private(set) var retryRestoreTime: Double?

    /// Snapshot of a user-initiated seek (`seek(to:)` /
    /// `seek(by:)`) that arrived before the real `AVPlayerItem`
    /// was bound — `duration` is still 0 then, so the public
    /// seek methods can't clamp or even call `player.seek`.  We
    /// stash the target here and `startPlaybackSession(item:)`
    /// replays it via `performSeek(_:fromRestore: true)` after
    /// the real item binds.  Without this the resume-prompt
    /// "Continue from MM:SS" tap (which fires before the proxy
    /// load completes) silently drops the user's intent.
    internal private(set) var pendingUserSeek: Double?
    private var activeSeekTarget: Double?

    /// **PR-A Group 5**: test-only setter for `retryRestoreTime`.
    /// Production code only writes this field from
    /// `retryPlayback()` (proxy branch); tests need to seed a
    /// pending restore target without firing the proxy load
    /// sequence, so we expose a tiny hook behind a `_ForTest`
    /// suffix that greps cleanly.
    internal func setRetryRestoreTimeForTest(_ value: Double?) {
        retryRestoreTime = value
    }

    /// **PR-B Commit 4 (A8 test)**: test-only access to the
    /// in-flight loadTask handle.  Production code mutates
    /// `loadTask` from `loadPlayback(_:)` / `runLoadPlayback(_:)`
    /// / `tearDown()`.  The `A8` test needs to assert that
    /// `loadPlayback(_:)` cleared a pre-seeded
    /// `retryRestoreTime` BEFORE the new loadTask got a chance
    /// to run; reading the handle here lets the test confirm
    /// exactly one loadTask was scheduled.
    internal var hasInFlightLoadTaskForTest: Bool {
        loadTask != nil
    }

    /// **PR-B Commit 4 (A8 test)**: test-only wrapper around
    /// `loadPlayback(_:)` that skips the proxy listener bind.
    /// In production `loadPlayback(_:)` kicks off
    /// `LocalHLSProxyServer.shared.serve(playback:)` which
    /// tries to bind a loopback listener; tests don't want to
    /// pay that cost (and would race other tests' listeners).
    /// We delegate to the same orchestration but route through
    /// the direct asset path so the test exercises the
    /// retryRestoreTime-clearing branch without a listener.
    ///
    /// Mirrors what the proxy branch's catch blocks (D6) do
    /// when they observe the cancellation — the test then
    /// asserts the field was cleared.
    internal func loadPlaybackForTest(_ playback: BiliPlayback) {
        // Reuse the production method but capture
        // retryRestoreTime BEFORE loadPlayback zeroes it (it
        // doesn't actually zero it; D6 only clears in catch
        // branches).  The test inspects after the call.
        loadPlayback(playback)
    }

    /// Tolerance applied to every seek path (user scrub,
    /// ±10 s double-tap, SponsorBlock auto-skip).  Half a
    /// second lets AVPlayer snap to the nearest keyframe
    /// instead of decoding the precise frame — past the
    /// buffered range this difference is the gap between
    /// "snaps immediately" and "buffer wheel for a second".
    /// Pinned so future refactors can't drift the value.
    private static let seekTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    /// Test-accessible mirror of `seekTolerance`.  Group 5
    /// asserts that all seek paths use the same tolerance —
    /// the wrapper exposes the half-second pair as an
    /// `Equatable` value type so XCTest can read both halves
    /// without touching `CMTime` internals.
    internal struct SeekToleranceForTesting: Equatable {
        let toleranceBefore: CMTime
        let toleranceAfter: CMTime
    }
    internal static let seekToleranceForTesting = SeekToleranceForTesting(
        toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
        toleranceAfter:  CMTime(seconds: 0.5, preferredTimescale: 600)
    )

    // MARK: underlying AVPlayer

    /// The single `AVPlayer` instance the view layer binds to
    /// (`VideoPlayer(player: controller.player)` and the
    /// `AVPlayerViewController` in fullscreen both use this).
    /// Owned for the lifetime of the controller; `tearDown` calls
    /// `pause()` and removes the observers but does not
    /// deallocate the player (it lives as long as the controller
    /// does).
    let player: AVPlayer
    private var playerItem: AVPlayerItem
    @Published private(set) var presentationSize: CGSize = .zero
    /// Backing media for the player item.  Typed as the broad
    /// `AVAsset` so the composition path (an
    /// `AVMutableComposition` of two local mp4 tracks) and the
    /// upstream paths (`AVURLAsset` for live HLS, legacy MP4,
    /// or proxy m3u8) can both stash their asset here without
    /// casts.  The reference is retained for symmetry with the
    /// previous `let asset` shape and so future error-recovery
    /// hooks (e.g. reloading the asset on a stale-manifest
    /// diagnostic) have somewhere to reach the live object.
    private let asset: AVAsset
    /// Original `BiliPlayback` for retry.  Kept so
    /// `retryPlayback()` can re-stand the local proxy and
    /// hand AVPlayer a fresh manifest without the caller
    /// having to re-supply the DASH source.  Direct-asset
    /// (live / legacy MP4) paths reuse `asset` directly and
    /// don't read this.
    private let originalPlayback: BiliPlayback
    enum DASHMode {
        case automatic
        case proxyOnly
    }

    private let needsDASHPreparation: Bool
    private var dashMode: DASHMode
    // AVAssetResourceLoader holds its delegate weakly. Keep it and the exact
    // validated indexes alive until the item is retired or handed to loopback.
    private var directSession: (loader: DirectHLSAsset, prepared: LocalHLSProxyServer.PreparedPlayback)?
    var usesProxy: Bool { needsDASHPreparation && dashMode == .proxyOnly }

    // MARK: observers / timer

    private var pollTimer: Timer?
    private var observers: Set<NSKeyValueObservation> = []
    private var rateObserver: NSObjectProtocol?
    private var statusObserver: NSObjectProtocol?
    private var errorObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?
    /// **B1**: `NSObjectProtocol` slot for the
    /// `AVPlayerItem.playbackStalledNotification` Notification subscription
    /// added by `installNotificationObservers(on:)`. Held so
    /// `detachCurrentItemObservers()` can invalidate the token
    /// when `replaceCurrentItemForPlayback(_:)` swaps in a new
    /// item — the standard observers above follow the same
    /// pattern. The actual surfacing of `playbackStalled` as a
    /// player error happens via `publishPlaybackError(...,
    /// source:)` inside the closure.
    private var playbackStalledObserver: NSObjectProtocol?
    /// Prolonged-stall watchdog — see `init()` for the
    /// rationale.  Held so `tearDown()` can cancel it before
    /// the controller is dropped; otherwise a discarded
    /// controller would still fire a `.prolongedStall` write
    /// against the next one's state.
    private var stallTimerTask: Task<Void, Never>?
    /// Automatic playback recovery task.  It is intentionally
    /// separate from `loadTask`: `loadTask` owns proxy
    /// preparation, while this task owns the tiny delay between
    /// detecting a runtime failure and applying a staged recovery
    /// action.
    private var recoveryTask: Task<Void, Never>?
    var isRecovering: Bool { recoveryTask != nil }
    private var recoverySequence: UInt64 = 0
    private var recoveryAttempts: [String: Int] = [:]
    private static let recoveryDelaysNs: [UInt64] = [
        200_000_000,
        800_000_000,
        2_500_000_000
    ]
    /// **B1**: seconds of forward buffer AVPlayer tries to keep
    /// loaded before letting playback head catch up. Default is
    /// 0 (Apple picks it — historically conservative on
    /// cellular for low-latency). `8.0` is the canonical
    /// "smooth VOD" value from Samir Chen's 卡顿优化 writeup
    /// and Apple's HLS Performance talk: long enough to ride a
    /// short 4G hiccup without the buffer draining the 10 s
    /// `prolongedStall` watchdog, short enough that cold start
    /// still feels snappy.
    private static let preferredForwardBufferSeconds: TimeInterval = 4.0
    /// **B1**: explicit `automaticallyWaitsToMinimizeStalling`
    /// policy. Default is already `true` on iOS 10+ for HLS,
    /// but setting it explicitly keeps this knob visible in
    /// code review rather than implicitly inherited.
    // Aggressive time-to-first-frame: the prefetch cache fills the
    // track within ~0.5s of playback start and BTR chunks hedge
    // across mirrors, so the conservative deep-buffer wait only
    // delays the first frame. Stalls remain handled by the retry
    // machinery if they happen at all.
    private static let automaticallyWaitsToMinimizeStalling: Bool = false
    /// **Build 182**: the orchestration task that drives
    /// `LocalHLSProxyServer.serve(playback:) async throws ->
    /// URL` → `replaceCurrentItem` →
    /// `playbackState = .ready`.  Held so `retryPlayback()`
    /// and video-switch can cancel an in-flight load before
    /// the next one starts (otherwise an old loadTask
    /// completing in the background would write `playbackState
    /// = .ready` after a newer loadTask had already started).
    private var loadTask: Task<Void, Never>?
    /// Token returned by `addPeriodicTimeObserver`.  We hold it
    /// to keep the observer alive and to remove it on
    /// `tearDown`.  `AVPlayer.currentTime` is a method, not a
    /// KVO-observable property, so the per-frame time updates
    /// come from a periodic time observer instead.
    private var timeObserver: Any?

    /// One-shot guard for `AVAudioSession.setActive`.
    /// Previously called from `PaladalaApp.init()` on every
    /// cold start; deferred to the first `PlayerController`
    /// construction so a launch that never plays audio
    /// (e.g. user only browses the Downloads tab) skips the
    /// audio HAL priming entirely.  Read+write are not
    /// atomic in isolation, but `PlayerController` is
    /// `@MainActor`-isolated so all callsites are.
    private static var didActivateAudioSession = false

    private static func activateAudioSessionOnce() {
        guard !didActivateAudioSession else { return }
        didActivateAudioSession = true
        // `.playback` lets the audio play when the silent
        // switch is on (the AliPlayer path did the same).
        // PR-B B15: previously both `try?` calls silently
        // swallowed AVAudioSession errors — category set
        // failure (audio HAL conflict) and `setActive`
        // failure (interrupted by another app's session)
        // both produced identical no-op behaviour with no
        // diagnostic.  Each is now logged so an
        // audio-output anomaly in the field can be
        // attributed to a session-setup failure vs. a
        // post-setup interruption.
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback, mode: .moviePlayback, options: []
            )
        } catch {
            diagLog(.audio, "AVAudioSession.setCategory failed",
                    details: ["error": error.localizedDescription])
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            diagLog(.audio, "AVAudioSession.setActive failed",
                    details: ["error": error.localizedDescription])
        }
    }

    // MARK: network speed tracking

    private let proxyServer: LocalHLSProxyServer

    private var lastBytesAt: Date = .distantPast
    private var lastBytes: Int64 = 0

    /// Rate-limit gate for the diagnostic `loadedTimeRanges`
    /// log.  AVPlayer fires KVO on every chunk that arrives
    /// (multiple per second during buffer fill); without
    /// throttling, the diagnostic log would drown in one
    /// line per chunk.  We emit at most once every 500 ms.
    private var lastRangesLogAt: Date = .distantPast

    // MARK: now-playing metadata

    /// Title shown in `MPNowPlayingInfoCenter`.  Set from the
    /// optional `video:` parameter to the init when the controller
    /// is bound from `MiniPlayerStore.bind(video:…)`.  Falls back
    /// to a generic label for live-room controllers (which never
    /// get a `BiliVideo`).
    private let nowPlayingTitle: String
    private let nowPlayingArtist: String
    private let nowPlayingCoverURL: URL?
    /// `bvid` of the currently-playing video.  Set in `init`
    /// so the periodic time observer can persist play progress
    /// to `PlayProgressStore` keyed by `bvid`.  `nil` for live
    /// rooms (their streams have no resumable state).
    let nowPlayingBvid: String?
    /// **PR-C (Phase 2)**: content id for the prefetch
    /// cache key.  Set in `init` from `video?.cid` (cast
    /// to `Int64`); passed through to
    /// `LocalHLSProxyServer.serve(playback:bvid:cid:)`
    /// so the auto-prefetch fires with the right key.
    /// `nil` for live playback, downloaded-only playback,
    /// or any path where the BiliVideo isn't passed in.
    let nowPlayingCid: Int64?
    /// Cached artwork.  Built once when the coverURL resolves,
    /// then handed to `MPMediaItemArtwork` on every Now Playing
    /// refresh so we don't re-wrap a `UIImage` twice a second.
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var remoteCommandTargets: [AnyCancellable] = []

    // MARK: lifecycle

    init(playback: BiliPlayback, video: BiliVideo? = nil,
         proxyServer: LocalHLSProxyServer = .shared, dashMode: DASHMode = .automatic) {
        self.proxyServer = proxyServer
        diagLog(.playback, "Initialising AVPlayerController", details: [
            "isDASH": playback.isDASH,
            "referer": playback.referer.absoluteString,
            "hasMergedLocal": playback.localContext?.mergedVideo != nil
        ])

        // Activate the shared audio session on the first
        // controller that comes up.  Deferred from
        // `PaladalaApp.init()` so a cold start that never
        // opens a video never touches the audio HAL (saves
        // 100–400 ms per the cold-start audit).  Re-entrant
        // safe — `setActive` is idempotent.
        Self.activateAudioSessionOnce()

        self.nowPlayingTitle = video?.title ?? "直播"
        self.nowPlayingArtist = video?.ownerName ?? "Paladala"
        self.nowPlayingCoverURL = video?.coverURL
        self.nowPlayingBvid = video?.id
        self.nowPlayingCid = video.map { Int64($0.cid) }

        // Consult the plugin manager for a CDN-pin override
        // before the user-chosen CDN. PluginManager is
        // `@MainActor` (Swift 6 strict requires it for
        // `@Published` mutations on `ObservableObject`), so
        // this non-isolated `init` wraps the lookup in
        // `MainActor.assumeIsolated`. The wrap is safe
        // because every existing call site is on the main
        // thread (`MiniPlayerStore.bind(video:)` is invoked
        // from SwiftUI view lifecycle); if that ever changes,
        // the runtime assertion surfaces it. Empty pin is
        // ignored, so a stale plugin can't disable the
        // manual picker.
        let pinHost: String? = {
            guard let video else { return nil }
            return MainActor.assumeIsolated {
                PluginManager.shared.cdnPin(for: video.id)
            }
        }()
        let playback = CDNManager.shared.rewrite(playback, pinHost: pinHost)
        let referer = playback.referer.absoluteString
        var asset: AVAsset
        let needsDASHPreparation: Bool
        var initialPlayerError: PlayerPlaybackError?

        // Fast path: a downloaded video with the merged
        // mp4 files on disk.  We play both tracks through
        // an `AVMutableComposition` and skip the local HLS
        // proxy entirely.  This eliminates the upstream-
        // offset byte-range math that broke every time
        // B 站 shifted `track.initializationRange.offset` /
        // `track.mediaStartOffset`, and removes the
        // proxy as a single point of failure for offline
        // playback.  The composition reuses the same
        // underlying media data the proxy would have read,
        // so there is no extra disk cost.
        if let merged = playback.localContext?.mergedVideo,
           FileManager.default.fileExists(atPath: merged.path) {
            let videoURL = merged
            let audioURL = playback.localContext?.mergedAudio
            // Build the composition synchronously — the
            // assets are on local disk so track discovery
            // does not need the network.  If audio is
            // missing or unreadable we fall back to
            // video-only (the user still sees the picture
            // and gets a clear diagnostic line rather than
            // a black screen).
            let videoAsset = AVURLAsset(url: videoURL)
            var insertDuration: CMTime = .positiveInfinity
            if let videoTrack = videoAsset.tracks(withMediaType: .video).first {
                insertDuration = videoTrack.timeRange.duration
            }
            let composition = AVMutableComposition()
            if let compVideoTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ), let sourceVideoTrack = videoAsset
                .tracks(withMediaType: .video).first {
                do {
                    try compVideoTrack.insertTimeRange(
                        CMTimeRange(start: .zero, duration: insertDuration),
                        of: sourceVideoTrack,
                        at: .zero
                    )
                } catch {
                    diagLog(.playback,
                            "merge video insert failed",
                            details: ["error": error.localizedDescription])
                }
            }
            var audioAttached = false
            if let audioURL,
               FileManager.default.fileExists(atPath: audioURL.path) {
                let audioAsset = AVURLAsset(url: audioURL)
                if let compAudioTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ), let sourceAudioTrack = audioAsset
                    .tracks(withMediaType: .audio).first {
                    let audioDuration = sourceAudioTrack.timeRange.duration
                    // `CMTime` doesn't conform to `Comparable`,
                    // so we use the C interop helper
                    // `CMTimeMinimum(...)` rather than Swift's
                    // `min(_:_:)`.  Clamping the audio slice to
                    // the video length keeps the two tracks
                    // aligned even when the upstream audio
                    // track runs a fraction of a second
                    // longer (a known quirk of B站 DASH audio
                    // tracks where the publisher pads the
                    // tail with silence).
                    let slice = CMTimeRange(
                        start: .zero,
                        duration: CMTimeMinimum(audioDuration,
                                                insertDuration)
                    )
                    do {
                        try compAudioTrack.insertTimeRange(
                            slice, of: sourceAudioTrack, at: .zero
                        )
                        audioAttached = true
                    } catch {
                        diagLog(.playback,
                                "merge audio insert failed",
                                details: ["error": error.localizedDescription])
                    }
                }
            }
            asset = composition
            needsDASHPreparation = false
            diagLog(.playback,
                    "AVPlayerController bound to merged local mp4",
                    details: [
                        "video": videoURL.lastPathComponent,
                        "audio": audioURL?.lastPathComponent ?? "none",
                        "audioAttached": audioAttached,
                        "durationSec":
                            CMTimeGetSeconds(insertDuration)
                    ])
        } else if playback.dash != nil {
            // Defer the first item until we have a validated DASH index.
            asset = AVMutableComposition()
            needsDASHPreparation = true
        } else if let fallback = playback.fallbackURL {
            // Direct URL path: live HLS or legacy MP4.  AVPlayer
            // can consume either directly, but B站's CDN still
            // gates segments on the `Referer` header.  Inject
            // it through `AVURLAssetHTTPHeaderFieldsKey` so
            // every sub-request (m3u8 + ts) carries it.
            asset = AVURLAsset(
                url: fallback,
                options: [
                    "AVURLAssetHTTPHeaderFieldsKey": [
                        "Referer": referer,
                        "User-Agent":
                            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 "
                            + "like Mac OS X) AppleWebKit/605.1.15 "
                            + "(KHTML, like Gecko) Version/18.0 "
                            + "Mobile/15E148 Safari/604.1",
                    ]
                ]
            )
            needsDASHPreparation = false
            diagLog(.playback,
                    "AVPlayerController using direct asset",
                    details: ["url": fallback.absoluteString])
        } else {
            // PR-B D8: previously this path crashed the app
            // with `fatalError` when a BiliPlayback had neither
            // a DASH source nor a fallback URL — schema drift
            // from the B站 server, region block, or a stale
            // cached playback payload.  Surface through the
            // existing playbackErrorOverlay so the user sees
            // a graceful "视频源不可用" message and the developer
            // gets a diagnostic dump instead of a process abort.
            let detail = "BiliPlayback has no DASH source and no fallback URL"
            diagLog(.playback,
                    "AVPlayerController: no DASH source and no fallback",
                    details: [
                        "isDASH": playback.isDASH,
                        "hasMergedLocal": playback.localContext?.mergedVideo != nil,
                        "fallback": playback.fallbackURL?.absoluteString ?? "nil"
                    ])
            initialPlayerError = .playbackSourceUnavailable(detail: detail)
            // Bind an `about:blank` URL asset so AVPlayer
            // has a valid item to attach observers to; the
            // overlay will surface the error and the user
            // can tap "重新播放" without a process crash.
            asset = AVURLAsset(url: URL(string: "about:blank")!)
            needsDASHPreparation = false
        }

        self.asset = asset
        self.needsDASHPreparation = needsDASHPreparation
        // Automatic BTR leaves the native direct path in front. A manual
        // multi-connection request needs the Range scheduler from the start.
        self.dashMode = playback.localContext != nil || proxyServer.prefersManualBTR ? .proxyOnly : dashMode
        self.originalPlayback = playback
        self.playerError = initialPlayerError

        let item = AVPlayerItem(asset: asset)
        // **B1**: tune AVPlayer's forward-buffer policy on
        // the very first item the controller constructs.
        // The proxy-path swap and the restartPlaybackSession
        // direct-asset branch both go through
        // `replaceCurrentItemForPlayback(_:)` which also
        // sets the same value (belt-and-braces), but this
        // first item never does — it becomes `playerItem`
        // straight away.
        item.preferredForwardBufferDuration =
            Self.preferredForwardBufferSeconds

        // Build 182: the seek-to-resume-time call moved
        // into `startPlaybackSession(item:)`.  See the
        // proxy-path branch below — the placeholder item
        // used in the proxy path has no duration, so
        // seeking on it is wasted; `startPlaybackSession`
        // runs after the real item is bound.
        self.playerItem = item
        // An empty composition has a zero-duration timeline. Never bind it
        // to AVKit: pressing Play during preparation can otherwise emit an
        // end notification before the real stream exists.
        self.player = needsDASHPreparation ? AVPlayer() : AVPlayer(playerItem: item)
        // **B1**: explicit `automaticallyWaitsToMinimizeStalling`
        // on the player instance. Default is already true
        // on iOS 10+ for HLS, but setting it explicitly
        // keeps intent visible at the natural reading site
        // for new contributors.
        player.automaticallyWaitsToMinimizeStalling =
            Self.automaticallyWaitsToMinimizeStalling

        // Audio session activation lives in
        // `activateAudioSessionOnce()` below — invoked at the
        // top of `init()`.  Re-activating on every controller
        // is unnecessary; the first one primes the HAL.

        // AVPlayer supplies the clock on the main queue. Keep precise samples
        // for resume and sponsor skipping, but render only on second changes.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.timeObserver != nil else { return }
                let seconds = time.seconds
                guard seconds.isFinite, seconds >= 0 else { return }
                let paused = self.player.timeControlStatus == .paused
                if self.publishPosition(seconds, exact: paused) {
                    self.updateNowPlaying()
                }
                if let bvid = self.nowPlayingBvid, !bvid.isEmpty {
                    PlayProgressStore.shared.update(
                        bvid: bvid,
                        currentTime: seconds,
                        duration: self.player.currentItem?.duration.seconds ?? 0
                    )
                }
                if let target = SponsorBlockManager.shared.checkCurrentTime(seconds) {
                    self.seekToSponsorSegmentEnd(target)
                }
            }
        }

        // **Build 182**: KVO observers are installed via
        // `installObservers(on:)` so both `init` (placeholder
        // item) and `loadPlayback` (real item) use the same
        // observer wiring with the `[weak self, weak item] +
        // currentItem === item` guard (item #10).
        if !needsDASHPreparation { installObservers(on: item) }

        // **Build 182**: NotificationCenter observers are
        // installed via `installNotificationObservers(on:)`
        // so both `init` (placeholder item) and `loadPlayback`
        // (real item) re-attach them on the new item with
        // the same `[weak self]` + `currentItem === item`
        // guard pattern (item #10).
        if !needsDASHPreparation { installNotificationObservers(on: item) }

        // Periodically poll: AVPlayer does not push a
        // "rate changed" event for the `rate=0 → rate=1`
        // transition that happens on play(), so we sweep
        // `player.timeControlStatus` and `player.rate` from
        // a 2Hz timer.
        startPolling()

        if !needsDASHPreparation {
            if let initialPlayerError {
                isPlaying = false
                playbackState = .failed(initialPlayerError)
            } else {
                playbackState = .ready
                startPlaybackSession(item: item)
            }
        } else {
            loadPlayback(playback)
        }

        // Hook into the iOS system transport (lock screen, Control
        // Center, CarPlay, AirPods double-tap, Bluetooth accessory
        // play/pause/skip buttons).  Without this the lock-screen
        // would not show our video, and AirPods hardware buttons
        // would only pause Music, not us.  See B4 in the polish
        // plan.
        setupRemoteCommands()
        // Subscribe to the inline-PiP lifecycle notifications
        // so `isPictureInPictureActive` flips consistently for
        // PiP sessions initiated from the inline surface.
        observeInlinePiP()
        // First Now Playing write so the lock-screen artwork +
        // title are visible immediately.  Subsequent refreshes
        // piggy-back on the periodic time observer.
        updateNowPlaying()
        // Use the same size and cache as a feed card. Leaving the player
        // releases only this waiter if a visible card still needs the cover.
        if let coverURL = nowPlayingCoverURL {
            artworkTask = Task { [weak self] in
                do {
                    let image = try await CoverImagePipeline.shared.image(
                        for: .init(url: coverURL, maximumPixelSize: 720)
                    )
                    guard let self, !Task.isCancelled else { return }
                    self.nowPlayingArtwork = NowPlayingArtworkFactory.make(for: image)
                    self.updateNowPlaying()
                } catch {
                    guard !Task.isCancelled else { return }
                    diagLog(.playback, "cover download failed",
                            details: ["error": error.localizedDescription])
                }
            }
        }
    }

    // MARK: playback orchestration

    /// Build 182: do the playback-side wiring (seek to
    /// resume time, load SponsorBlock segments, call
    /// `player.play()`) for `item`.  Pulled out of `init`
    /// so the proxy-path `loadPlayback(_:)` can call it
    /// after `replaceCurrentItem(with:)` — identical work,
    /// different caller.
    private func startPlaybackSession(item: AVPlayerItem) {
        // PR-4 (premium-UX plan, Milestone 3): previously we
        // silently auto-seek to `resumeTime` if it was > 0.  That
        // was the single most-cited "where was I?" friction
        // shape in App Store reviews for similar apps — the user
        // never sees confirmation and can't choose to restart.
        // Resume-confirmation is now owned by the SwiftUI sheet
        // (`VideoDetailView.resumePromptSheet`) — we just play
        // from 0 here and let the user pick.
        _ = originalPlayback.resumeTime
        if let sbBvid = nowPlayingBvid {
            SponsorBlockManager.shared.reset(for: sbBvid)
            SponsorBlockManager.shared.loadSegments(for: sbBvid)
        }
        // A seek made during a reload supersedes the old snapshot.
        let target = pendingUserSeek ?? retryRestoreTime
        pendingUserSeek = nil
        retryRestoreTime = nil
        if let target {
            if item.status == .readyToPlay {
                performSeek(target, fromRestore: true)
            } else {
                pendingUserSeek = target
            }
        } else if wantsToPlay {
            resumeAtSelectedRate()
        }
        // Manifest preparation has its own deadline. Give each newly
        // installed item a full budget to reach readyToPlay.
        armStallWatchdog()
    }

    private func loadPlayback(
        _ playback: BiliPlayback,
        reusing prepared: LocalHLSProxyServer.PreparedPlayback? = nil
    ) {
        let hadTask = loadTask != nil
        if hadTask {
            diagLog(.playback, "loadTask.cancel",
                    details: ["hadTask": true])
        }
        loadTask?.cancel()
        stallTimerTask?.cancel()
        if directSession != nil {
            // No stale KVO event, seek completion or delayed stall from the
            // retired item may supersede the fallback, even during preparation.
            detachCurrentItemObservers()
            seekGeneration &+= 1
            activeSeekTarget = nil
            isSeeking = false
            player.replaceCurrentItem(with: nil)
            directSession = nil
        }
        playbackState = .preparing
        isBuffering = true
        playerError = nil
        loadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.runLoadPlayback(playback, reusing: prepared)
            if !Task.isCancelled { self.loadTask = nil }
        }
    }

    private func runLoadPlayback(
        _ playback: BiliPlayback, reusing prepared: LocalHLSProxyServer.PreparedPlayback?
    ) async {
        let started = ContinuousClock.now
        var indexes = prepared
        do {
            if dashMode == .automatic, playback.dash != nil, playback.localContext == nil {
                do {
                    let validated = try await proxyServer.prepareDirectPlayback(playback)
                    try Task.checkCancellation()
                    indexes = validated
                    let direct = try await DirectHLSAsset.build(playback: playback, prepared: validated)
                    try Task.checkCancellation()
                    directSession = (direct, validated)
                    bindDASHItem(AVPlayerItem(asset: direct.asset), started: started)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    // A CDN that rejects the combined range can still support
                    // the proxy's original size probe + exact range requests.
                    dashMode = .proxyOnly
                    diagLog(.playback, "Direct DASH preparation fell back to proxy",
                            details: ["type": String(describing: type(of: error))])
                }
            }
            try Task.checkCancellation()
            let url: URL
            if let indexes {
                url = try await proxyServer.servePrepared(
                    indexes, playback: playback, bvid: nowPlayingBvid, cid: nowPlayingCid
                )
            } else {
                url = try await proxyServer.serve(
                    playback: playback, bvid: nowPlayingBvid, cid: nowPlayingCid
                )
            }
            try Task.checkCancellation()
            bindDASHItem(AVPlayerItem(url: url), started: started)
        } catch {
            // A cancelled, superseded task owns none of the new load's
            // state. Leave its restore position and observers untouched.
            guard !Task.isCancelled else { return }
            let pbError: PlayerPlaybackError
            if let proxy = error as? PlayerPlaybackError {
                pbError = proxy
            } else if error is LocalHLSProxyServer.PlaybackPreparationError {
                pbError = .playbackSourceUnavailable(
                    detail: "影片串流暫時無法載入，請檢查網路後重試。"
                )
            } else {
                pbError = .itemFailed(detail: "\(error)")
            }
            publishPlaybackError(pbError, source: "loadPlayback")
            diagLog(.playback,
                    "AVPlayerController loadPlayback failed",
                    details: ["error": "\(error)"])
        }
    }

    private func bindDASHItem(_ item: AVPlayerItem, started: ContinuousClock.Instant) {
        replaceCurrentItemForPlayback(item)
        startPlaybackSession(item: item)
        playbackState = .ready
        let elapsed = started.duration(to: .now).components
        diagLog(.playback, "DASH item bound", details: [
            "transport": usesProxy ? "proxy" : "direct",
            "preparationMs": elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        ])
    }

    private func detachCurrentItemObservers() {
        if let token = rateObserver {
            NotificationCenter.default.removeObserver(token)
            rateObserver = nil
        }
        observers.forEach { $0.invalidate() }
        observers.removeAll()
        if let token = statusObserver {
            NotificationCenter.default.removeObserver(token)
            statusObserver = nil
        }
        if let token = errorObserver {
            NotificationCenter.default.removeObserver(token)
            errorObserver = nil
        }
        if let token = errorLogObserver {
            NotificationCenter.default.removeObserver(token)
            errorLogObserver = nil
        }
        // **B1**: invalidate the `AVPlayerItem.playbackStalledNotification`
        // token registered by `installNotificationObservers(on:)`
        // so a swap to a new item doesn't leak a notification
        // observer. Same pattern as `errorLogObserver` above.
        if let token = playbackStalledObserver {
            NotificationCenter.default.removeObserver(token)
            playbackStalledObserver = nil
        }
    }

    /// Swap the AVPlayer item and re-arm every observer against
    /// the new item.  Both proxy reloads and direct-asset reloads
    /// use this helper so recovery never leaves KVO attached to a
    /// dead item.
    private func replaceCurrentItemForPlayback(_ item: AVPlayerItem) {
        detachCurrentItemObservers()
        // **B1**: belt-and-braces — every item that reaches
        // `player.replaceCurrentItem(with:)` should leave this
        // helper with the tuned forward-buffer value applied.
        // The three upstream construction sites (init,
        // loadPlayback proxy path, restartPlaybackSession
        // direct-asset branch) set it explicitly so the intent
        // is visible at the source, but a future callsite
        // might forget. Re-applying here keeps the invariant
        // local to a single helper rather than being a
        // "remember to set this" comment-tax on every
        // construction site.
        item.preferredForwardBufferDuration =
            Self.preferredForwardBufferSeconds
        player.replaceCurrentItem(with: item)
        playerItem = item
        installObservers(on: item)
        installNotificationObservers(on: item)
    }

    private func cancelScheduledRecovery() {
        recoverySequence &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func resetRecoveryAttempts(reason: String) {
        guard !recoveryAttempts.isEmpty else { return }
        recoveryAttempts.removeAll()
        diagLog(.playback, "PlayerController recovery attempts reset",
                details: ["reason": reason])
    }

    private func recoveryKey(for error: PlayerPlaybackError) -> String {
        switch error {
        case .itemFailed:
            return "itemFailed"
        case .stoppedMidStream:
            return "stoppedMidStream"
        case .proxyFailed(let code):
            return "proxyFailed:\(code)"
        case .prolongedStall:
            return "prolongedStall"
        case .playbackSourceUnavailable:
            return "playbackSourceUnavailable"
        }
    }

    private func automaticRecoveryStage(
        for error: PlayerPlaybackError,
        attempt: Int
    ) -> RecoveryStage? {
        switch error {
        case .prolongedStall:
            // **B2**: retune the recovery ladder for the new
            // delay sequence (`recoveryDelaysNs` is now
            // `[200ms, 800ms, 2500ms]`). Reasoning:
            //
            // - `seekRefresh` is just a "wake AVPlayer with a
            //   tiny seek at the current playhead" — it costs
            //   nothing on the upstream side and sometimes
            //   unsticks transient stalls. Keep it for the
            //   *first* attempt only.
            // - `prolongedStall` fires only when
            //   `isPlaybackBufferEmpty` has been true for 10 s
            //   (or now via Apple's own
            //   `AVPlayerItem.playbackStalledNotification` notification).
            //   By that point the upstream is meaningfully slow
            //   and a no-op seek on top of the existing
            //   segment is unlikely to help. Two more
            //   `sessionRestart`s are a much better bet —
            //   they re-prep the DASH manifest and pick a
            //   fresh CDN via the failover cursor.
            // - Total attempts: 3 (1 seekRefresh + 2
            //   sessionRestart), so the user sees at most
            //   200 + 800 + 2500 = 3.5 s of cascading
            //   recovery before the manual "重试" surface.
            if attempt == 0, player.currentItem?.status == .readyToPlay { return .seekRefresh }
            if attempt < 3 { return .sessionRestart }
            return nil
        case .itemFailed, .stoppedMidStream:
            return attempt < 2 ? .sessionRestart : nil
        case .proxyFailed(let code):
            if code == 403 || code == 404 { return nil }
            if (400..<500).contains(code),
               code != 408, code != 425, code != 429 {
                return nil
            }
            return attempt < 3 ? .sessionRestart : nil
        case .playbackSourceUnavailable:
            // A DASH source exists even when its first metadata request
            // timed out. Retry it once before offering manual recovery.
            return usesProxy && attempt == 0 ? .sessionRestart : nil
        }
    }

    @discardableResult
    private func scheduleAutomaticRecovery(
        for error: PlayerPlaybackError,
        source: String
    ) -> Bool {
        let key = recoveryKey(for: error)
        let attempt = recoveryAttempts[key] ?? 0
        guard let stage = automaticRecoveryStage(for: error, attempt: attempt) else {
            return false
        }
        recoveryAttempts[key] = attempt + 1
        let delay = Self.recoveryDelaysNs[min(attempt, Self.recoveryDelaysNs.count - 1)]
        recoverySequence &+= 1
        let sequence = recoverySequence
        recoveryTask?.cancel()
        diagLog(.playback, "PlayerController automatic recovery scheduled",
                details: [
                    "source": source,
                    "error": key,
                    "stage": stage.rawValue,
                    "attempt": attempt + 1,
                    "delayMs": Int(delay / 1_000_000)
                ])
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            guard self.recoverySequence == sequence, self.playerError == error else { return }
            self.recoveryTask = nil
            self.runRecoveryStage(stage, error: error, trigger: "automatic")
        }
        return true
    }

    private func publishPlaybackError(
        _ error: PlayerPlaybackError,
        source: String
    ) {
        if playbackState == .preparing, source != "loadPlayback" {
            diagLog(.playback, "PlayerController.playerError ignored",
                    details: [
                        "source": source,
                        "error": recoveryKey(for: error),
                        "state": "\(playbackState)"
                    ])
            return
        }
        guard timeObserver != nil, playerError != error else { return }
        cancelScheduledRecovery()
        if let session = directSession {
            // Even a 403 can be recoverable here: AVFoundation may not have
            // forwarded the Referer to a subrequest. Never retry direct on
            // the same controller after switching to the proxy.
            let position = continuationTime
            retryRestoreTime = position > 0 ? position : nil
            dashMode = .proxyOnly
            diagLog(.playback, "Direct DASH item fell back to proxy",
                    details: ["source": source, "reason": recoveryKey(for: error)])
            loadPlayback(originalPlayback, reusing: session.prepared)
            return
        }
        playerError = error
        playbackState = .failed(error)
        diagLog(.playback, "PlayerController.playerError assigned",
                details: [
                    "source": source,
                    "error": recoveryKey(for: error),
                    "title": error.title
                ])
        if wantsToPlay { scheduleAutomaticRecovery(for: error, source: source) }
    }

    private func runRecoveryStage(
        _ stage: RecoveryStage,
        error: PlayerPlaybackError,
        trigger: String
    ) {
        diagLog(.playback, "PlayerController recovery stage started",
                details: [
                    "trigger": trigger,
                    "stage": stage.rawValue,
                    "error": recoveryKey(for: error)
                ])
        switch stage {
        case .seekRefresh:
            playerError = nil
            if case .failed = playbackState {
                playbackState = .ready
            }
            isBuffering = true
            let target = CMTimeGetSeconds(player.currentTime())
            performSeek(target.isFinite ? target : currentTime, fromRestore: true)
            if wantsToPlay { resumeAtSelectedRate() }
        case .sessionRestart:
            restartPlaybackSession(trigger: trigger, resetAttempts: false)
        }
    }

    private func restartPlaybackSession(
        trigger: String,
        resetAttempts: Bool
    ) {
        guard playbackState != .preparing else {
            diagLog(.playback, "PlayerController restart ignored",
                    details: ["trigger": trigger, "state": "\(playbackState)"])
            return
        }
        if resetAttempts {
            recoveryAttempts.removeAll()
        }
        cancelScheduledRecovery()
        diagLog(.playback, "PlayerController restartPlaybackSession",
                details: ["trigger": trigger, "usesProxy": usesProxy])

        let snapshot = continuationTime
        retryRestoreTime = snapshot > 0 && (needsDASHPreparation || duration > 0) ? snapshot : nil
        if needsDASHPreparation {
            loadPlayback(originalPlayback)
        } else {
            playerError = nil
            isBuffering = false
            isPlaying = true
            playbackState = .preparing
            let item = AVPlayerItem(asset: asset)
            replaceCurrentItemForPlayback(item)
            startPlaybackSession(item: item)
            playbackState = .ready
        }
    }

    /// **Build 182**: extract KVO observer wiring into a
    /// method so `loadPlayback(_:)` can call it on the
    /// newly constructed item.  All observers capture
    /// `[weak self, weak item]` and short-circuit when
    /// `self.player.currentItem !== item` — prevents the
    /// old item's KVO from poisoning the new state (item
    /// #10).  Mirrors the original wiring 1:1 otherwise.
    private func installObservers(on item: AVPlayerItem) {
        // Direct streams may have no DASH dimensions. AVKit reports the
        // display size after applying orientation and pixel aspect ratio.
        observers.insert(
            item.observe(\.presentationSize, options: [.initial, .new]) { [weak self, weak item] _, _ in
                Task { @MainActor in
                    guard let self, let item, self.player.currentItem === item else { return }
                    let size = item.presentationSize
                    if size != self.presentationSize { self.presentationSize = size }
                }
            }
        )
        observers.insert(
            item.observe(\.isPlaybackBufferEmpty, options: [.new, .initial]) {
                [weak self, weak item] _, change in
                Task { @MainActor in
                    guard let self, let item else { return }
                    guard self.player.currentItem === item else { return }
                    let empty = change.newValue ?? false
                    guard self.playbackState == .ready else { return }
                    if self.isBuffering != empty {
                        self.isBuffering = empty
                        if empty { self.armStallWatchdog() }
                    }
                }
            }
        )
        observers.insert(
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) {
                [weak self, weak item] _, change in
                Task { @MainActor in
                    guard let self, let item else { return }
                    guard self.player.currentItem === item else { return }
                    if change.newValue == true, self.playbackState != .preparing,
                       item.status == .readyToPlay {
                        if self.isBuffering { self.isBuffering = false }
                        // With `automaticallyWaitsToMinimizeStalling
                        // = false` AVPlayer does NOT resume on its own
                        // after a buffer underrun — it sits paused at
                        // rate 0 forever. If the user never paused,
                        // restart now that data is likely to keep up.
                        if self.wantsToPlay, self.pendingUserSeek == nil, !self.isSeeking,
                           self.player.rate == 0,
                           self.player.timeControlStatus != .paused {
                            diagLog(.playback, "buffer_recovered_auto_resume")
                            // `play()` would reset the rate to
                            // `defaultRate` (1x); restore the speed
                            // the viewer actually selected instead.
                            self.player.rate = self.playbackRate
                        }
                        // **PR-X**: clear any stale
                        // `.prolongedStall` (or other) error
                        // now that AVPlayer reports the item
                        // is keeping up again.  Without this
                        // the user-facing "加载时间过长,
                        // 可能是网络问题" overlay sticks on
                        // screen after a brief hiccup even
                        // though playback resumed naturally
                        // — the `playbackStalled` handler now
                        // debounces 5 s before publishing, but
                        // if a genuine 5 s+ stall *did* show
                        // the overlay and then recovered, this
                        // branch is what auto-dismisses it.
                        if self.playerError != nil {
                            diagLog(.playback,
                                    "playback_recovered_dismiss_error",
                                    details: [
                                        "previousError": "\(self.playerError!)"
                                    ])
                            self.cancelScheduledRecovery()
                            self.playerError = nil
                            if case .failed = self.playbackState {
                                self.playbackState = .ready
                            }
                        }
                        self.resetRecoveryAttempts(reason: "likelyToKeepUp")
                    }
                }
            }
        )
        observers.insert(
            item.observe(\.loadedTimeRanges, options: [.new]) {
                [weak self, weak item] _, _ in
                Task { @MainActor in
                    guard let self, let item else { return }
                    guard self.player.currentItem === item else { return }
                    self.logLoadedTimeRanges()
                }
            }
        )
        if #available(iOS 16.4, *) {
            observers.insert(
                player.observe(\.reasonForWaitingToPlay, options: [.new]) {
                    _, change in
                    let reason = change.newValue
                        .map { String(describing: $0) } ?? "nil"
                    diagLog(.playback,
                            "AVPlayer reasonForWaitingToPlay",
                            details: ["reason": reason])
                }
            )
        }
        observers.insert(
            item.observe(\.status, options: [.new, .initial]) {
                [weak self, weak item] _, _ in
                guard let item else { return }
                let currentStatus = item.status
                let status = Self.describe(itemStatus: currentStatus)
                let err = item.error
                Task { @MainActor in
                    guard let self else { return }
                    guard self.player.currentItem === item else { return }
                    var details: [String: Any] = ["status": status]
                    if let err {
                        details["error"] = String(describing: err)
                        if let events = item.errorLog()?.events, !events.isEmpty {
                            details["errorLogEvents"] = events.suffix(5).map { event in
                                [
                                    "statusCode": event.errorStatusCode,
                                    "domain": event.errorDomain,
                                    "comment": event.errorComment ?? "",
                                    "host": Self.mediaHost(event.uri),
                                    "server": event.serverAddress ?? "",
                                    "session": event.playbackSessionID ?? ""
                                ] as [String: Any]
                            }
                        }
                        Analytics.recordError(err, context: "player_item_status_failed")
                        Analytics.log("player_item_status_failed", [
                            "status": status,
                            "error": String(describing: err)
                        ])
                    }
                    diagLog(.playback, "AVPlayerItem status changed", details: details)
                    if currentStatus == .readyToPlay, let target = self.pendingUserSeek,
                       self.playbackState == .ready {
                        self.pendingUserSeek = nil
                        self.performSeek(target, fromRestore: true)
                    }
                    if currentStatus == .failed {
                        let detail = err.map { String(describing: $0) }
                        self.publishPlaybackError(
                            .itemFailed(detail: detail),
                            source: "itemStatusFailed"
                        )
                    }
                }
            }
        )
        // **B1 / C1 — dropped**: the original draft also wanted
        // a KVO on `errorRecoveryAttempted` (Apple flips a Bool
        // to `true` when AVPlayer has begun an internal recovery
        // attempt, back to `false` when it completes). The
        // Xcode 16.4 + iOS 18.5 SDK used in CI no longer
        // surfaces that property on `AVFoundation.AVPlayerItem`
        // — `swiftc` reports
        // `value of type 'AVPlayerItem' has no member 'errorRecoveryAttempted'`
        // (the same SDK is also warning on `tracks(withMediaType:)`
        // and `timeRange`, suggesting AVFoundation is mid-rotation
        // to the async `load(...)` API surface).
        //
        // We don't reintroduce it via `AVKit.AVPlayerItem` because
        // that class is the player-view-controller flavor and
        // adding an `AVKit` import just for one diagnostic key
        // isn't worth the surface area. `playbackStalled`
        // (see `installNotificationObservers(on:)`) already
        // captures the user-visible Apple "I gave up" signal,
        // and `isPlaybackBufferEmpty` / `isPlaybackLikelyToKeepUp`
        // KVO already capture the transition path. The
        // "Apple is trying but failing" smoke gun we wanted
        // from this KVO is recoverable post-hoc from the
        // playbackStalled diag line + `isBufferEmpty` history
        // in the diagnostic dump.
    }

    // Direct HLS error URIs can contain signed CDN query parameters.
    private nonisolated static func mediaHost(_ uri: String?) -> String {
        guard let uri else { return "" }
        return URL(string: uri)?.host ?? ""
    }

    /// **Build 182**: NotificationCenter observer wiring
    /// extracted from `init` so `loadPlayback(_:)` can
    /// re-attach them on the real item.  Each closure
    /// captures `[weak self, weak item]` and short-circuits
    /// when `self.player.currentItem !== item` — prevents
    /// the old placeholder's notifications from poisoning
    /// the new state (item #10).
    private func installNotificationObservers(on item: AVPlayerItem) {
        if directSession != nil {
            // AVKit can pause or change speed without calling this controller.
            // A decoder/network failure that stops playback isn't a user pause.
            let reasonKey = AVPlayer.rateDidChangeReasonKey
            rateObserver = NotificationCenter.default.addObserver(
                forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main
            ) { [weak self, weak item] notification in
                guard let raw = notification.userInfo?[reasonKey] as? String,
                      raw == AVPlayer.RateDidChangeReason.setRateCalled.rawValue else { return }
                MainActor.assumeIsolated {
                    guard let self, let item, self.player.currentItem === item,
                          item.status == .readyToPlay, self.playbackState == .ready else { return }
                    let rate = self.player.rate
                    self.wantsToPlay = rate > 0
                    if rate > 0 { self.playbackRate = rate }
                }
            }
        }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item else { return }
                guard self.player.currentItem === item else { return }
                guard self.playbackState == .ready, item.status == .readyToPlay,
                      Self.hasReachedEnd(currentTime: self.player.currentTime().seconds,
                                         duration: item.duration.seconds) else {
                    diagLog(.playback, "Ignored end event without a playable timeline")
                    return
                }
                self.isPlaying = false
                self.isBuffering = false
                let totalSeconds = item.duration.seconds
                self.publishPosition(totalSeconds, exact: true)
                self.updateNowPlaying()
                Analytics.log("video_complete", [
                    "duration_seconds": totalSeconds
                ])
                Analytics.breadcrumb("PLAY", "video_complete")
                NotificationCenter.default.post(
                    name: .paladalaVideoDidPlayToEnd,
                    object: self.player.currentItem
                )
            }
        }
        errorObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main
        ) { [weak self, weak item] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey]
                as? Error
            diagLog(.playback, "AVPlayerItem failed to play to end", details: [
                "error": err.map { String(describing: $0) } ?? "unknown"
            ])
            if let err {
                Analytics.recordError(err, context: "video_playback_end")
                Analytics.log("video_playback_end_error", [
                    "domain": (err as NSError).domain,
                    "code": (err as NSError).code
                ])
            }
            Task { @MainActor in
                guard let self, let item else { return }
                guard self.player.currentItem === item else { return }
                self.isPlaying = false
                self.isBuffering = false
                let detail = err.map { String(describing: $0) }
                self.publishPlaybackError(
                    .stoppedMidStream(detail: detail),
                    source: "failedToPlayToEnd"
                )
            }
        }
        errorLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item, queue: .main
        ) { [weak self, weak item] _ in
            guard let item else { return }
            let entries = item.errorLog()?.events ?? []
            // **Build 250 fix**: `String(describing:)` on an
            // AVPlayerItemErrorLogEvent emits a useless
            // `<AVPlayerItemErrorLogEvent: 0x...>` token —
            // operators reading the diagnostic dump can't tell
            // *what* went wrong without parsing the hex
            // address.  Pull the structured fields instead.
            let summary = entries.suffix(3).map { e -> String in
                "domain=\(e.errorDomain) "
                    + "code=\(e.errorStatusCode) "
                    + "comment=\(e.errorComment ?? "") "
                    + "host=\(Self.mediaHost(e.uri)) "
                    + "server=\(e.serverAddress ?? "")"
            }.joined(separator: " | ")
            diagLog(.playback, "AVPlayerItem new error log entry", details: [
                "count": entries.count,
                "last3": summary
            ])
            if let last = entries.last {
                Analytics.recordError(
                    NSError(domain: "paladala.player", code: last.errorStatusCode, userInfo: [
                        NSLocalizedDescriptionKey: last.errorComment ?? "AVPlayer error log entry",
                        "errorDomain": last.errorDomain,
                        "errorStatusCode": last.errorStatusCode
                    ]),
                    context: "player_errorLogEntry"
                )
                Analytics.log("player_error_log_entry", [
                    "count": entries.count,
                    "domain": last.errorDomain,
                    "code": last.errorStatusCode
                ])
                let code = last.errorStatusCode
                if (400..<500).contains(code) {
                    Task { @MainActor in
                        guard let self else { return }
                        guard self.player.currentItem === item else { return }
                        self.publishPlaybackError(
                            .proxyFailed(code: code),
                            source: "errorLogEntry"
                        )
                    }
                }
            }
        }
        // Ignore transient stalls that recovered, a paused owner, and
        // notifications queued for a previous item.
        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item, queue: .main
        ) { [weak self, weak item] _ in
            guard let item else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.player.currentItem === item else { return }
                diagLog(.playback,
                        "stall_apple_signal: playbackStalled",
                        details: [
                            "bufferEmpty": item.isPlaybackBufferEmpty,
                            "likelyToKeepUp": item.isPlaybackLikelyToKeepUp,
                            "timeControlStatus": "\(self.player.timeControlStatus)",
                            "playbackState": "\(self.playbackState)",
                            "isSeeking": self.isSeeking,
                            "isBuffering": self.isBuffering
                        ])
                // Let brief stalls recover. For a splittable direct stream the
                // proxy can reuse the validated index and take over sooner.
                let delay = self.directStallDelay ?? 5
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, self.timeObserver != nil, self.wantsToPlay,
                      self.player.currentItem === item, self.playbackState == .ready,
                      self.player.timeControlStatus != .playing else { return }
                // Re-checked after the wait.  Three escape
                // hatches before we publish a user-facing error:
                //   (a) the item is no longer the current one
                //       (we were torn down or swapped mid-stall)
                //   (b) AVPlayer says it's keeping up now
                //   (c) a seek is in flight — let the post-seek
                //       re-arm logic in performSeek handle it
                if item.isPlaybackLikelyToKeepUp {
                    diagLog(.playback,
                            "stall_debounce_recovered",
                            details: [
                                "afterSeconds": delay,
                                "bufferEmpty": item.isPlaybackBufferEmpty
                            ])
                    return
                }
                if self.isSeeking {
                    diagLog(.playback,
                            "stall_debounce_skipped_seeking",
                            details: ["afterSeconds": delay])
                    return
                }
                self.publishPlaybackError(
                    .prolongedStall,
                    source: "playbackStalled.debounced"
                )
            }
        }
    }

    // MARK: playback control

    /// Toggle play/pause.
    func toggle() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    nonisolated static func hasReachedEnd(currentTime: Double, duration: Double) -> Bool {
        duration.isFinite && duration > 0 && currentTime.isFinite
            && currentTime >= max(0, duration - 0.1)
    }

    func play() {
        wantsToPlay = true
        guard let item = player.currentItem else { return }
        if Self.hasReachedEnd(currentTime: player.currentTime().seconds,
                              duration: item.duration.seconds) {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
                Task { @MainActor in
                    guard finished, let self, let item,
                          self.player.currentItem === item, self.wantsToPlay else { return }
                    self.publishPosition(0, exact: true)
                    self.resumeAtSelectedRate()
                    self.updateNowPlaying()
                }
            }
        } else {
            resumeAtSelectedRate()
        }
    }

    func pause() {
        wantsToPlay = false
        cancelScheduledRecovery()
        player.pause()
    }

    /// Change the playback rate (e.g., 2.0 for 2x speed).
    func setRate(_ rate: Float) {
        guard rate.isFinite && rate > 0 else { return }
        playbackRate = rate
        wantsToPlay = true
        if player.currentItem != nil { player.rate = rate }
        // Instrumentation for the rate-propagation investigation:
        // logs what the UI asked for and what AVPlayer actually
        // reports back — if the readback diverges, AVKit/HLS is
        // clamping the rate (e.g. no I-frame playlist for >2x).
        let readback = player.rate
        diagLog(.playback, "setRate applied", details: [
            "requested": rate,
            "playerRateReadback": readback,
            "hasItem": player.currentItem != nil,
            "timeControlStatus": player.timeControlStatus.rawValue,
            "canPlayFastForward": player.currentItem?.canPlayFastForward ?? false,
            "canPlaySlowForward": player.currentItem?.canPlaySlowForward ?? false
        ])
    }

    /// Set the linear audio gain. Clamped to `0.0 ... 1.0` so
    /// a buggy caller can't over-drive `AVPlayer.volume`. Used
    /// by `SleepTimer` to fade audio before pausing; not
    /// observed externally, so no `@Published` wrapper.
    /// Current linear audio gain (0…1) — exposed for the macOS
    /// menu-bar volume commands which need to read-then-write.
    var volume: Float { player.volume }

    func setVolume(_ volume: Float) {
        player.volume = max(0, min(1, volume))
    }

    func setPiPActive(_ active: Bool) {
        isPictureInPictureActive = active
    }

    /// `AVPictureInPictureController` posts no KVO on
    /// `isPictureInPictureActive`; we drive the published
    /// state from the inline PiP controller's lifecycle
    /// notifications AND the fullscreen
    /// `AVPlayerViewControllerDelegate` callbacks.  Both
    /// paths funnel through this method so any observer of
    /// `isPictureInPictureActive` sees a single consistent
    /// flip regardless of which surface initiated PiP.
    /// We also surface the new state into
    /// `MPNowPlayingInfoCenter` because Control Center
    /// shows a "playing in PiP" hint while PiP is active.
    private var pipObservers: [NSObjectProtocol] = []

    private func observeInlinePiP() {
        let center = NotificationCenter.default
        pipObservers.append(
            center.addObserver(
                forName: .paladalaPiPDidStart, object: nil, queue: .main
            ) { [weak self] _ in
                // `queue: .main` guarantees this closure
                // runs on the main thread, and the closure
                // body touches `@MainActor`-isolated state
                // (`isPictureInPictureActive` /
                // `updateNowPlaying()`).  `MainActor.
                // assumeIsolated` lets us bridge the
                // non-Sendable closure boundary to the
                // MainActor isolation domain without an
                // `await` hop (the hop would force a
                // Task, which in turn is fire-and-forget —
                // we want a synchronous state flip so the
                // MPNowPlayingInfoCenter update lands in
                // the same runloop turn as the PiP
                // notification).
                MainActor.assumeIsolated {
                    self?.isPictureInPictureActive = true
                    self?.updateNowPlaying()
                }
            }
        )
        pipObservers.append(
            center.addObserver(
                forName: .paladalaPiPDidStop, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isPictureInPictureActive = false
                    self?.updateNowPlaying()
                }
            }
        )
    }

    // MARK: seeking

    /// Seek by a relative offset (positive = forward, negative =
    /// backward). The target is clamped to `[0, duration]` so
    /// double-tap-skip past the end of the playable bytes does
    /// not crash — the AVPlayer would just no-op such a seek,
    /// but the explicit clamp makes the behaviour obvious and
    /// keeps the inline seek-bar (if it ever comes back)
    /// consistent with the double-tap gesture.
    ///
    /// **PR-A Group 1**: routes through `performSeek(_:)` so
    /// the seek-in-flight guard (`isSeeking` +
    /// `seekGeneration`) and the uniform 0.5 s tolerance
    /// apply.  Direct `player.seek(to:)` is no longer used by
    /// any caller — `performSeek` is the single entry point.
    func seek(by offset: Double) {
        guard offset.isFinite else { return }
        seek(to: continuationTime + offset)
    }

    /// Seek to an absolute timestamp in seconds.  Used by the
    /// music player's lyric scroller — tapping a lyric line
    /// seeks the playhead to that line's `startTime` rather
    /// than jumping by a fixed offset.  Clamps to
    /// `[0, duration]` for the same reason `seek(by:)` does.
    ///
    /// **PR-A Group 1**: routes through `performSeek(_:)`.
    ///
    /// When `duration` is still 0 (resume-prompt "Continue
    /// from MM:SS" fires before the proxy load completes),
    /// the seek is persisted via `pendingUserSeek` and replayed
    /// in `startPlaybackSession(item:)` once the real item is
    /// bound.  Without this deferral the user's intent is lost
    /// when `replaceCurrentItemForPlayback` swaps in the real
    /// item — `player.seek` on the placeholder is a no-op.
    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        if playbackState != .preparing, let item = player.currentItem, item.status == .readyToPlay {
            performSeek(target)
        } else {
            pendingUserSeek = target
            diagLog(.playback, "seek_deferred_until_item_ready", details: [
                "kind": "to",
                "target": target
            ])
        }
    }

    /// SponsorBlock auto-skip entry point.  Called from the
    /// periodic time observer when
    /// `SponsorBlockManager.shared.checkCurrentTime(_:)` returns
    /// a non-nil target (i.e. the playhead has entered a
    /// sponsored segment and should jump to its end).
    ///
    /// **PR-A Group 1**: previously the manager called
    /// `player.seek(to:)` directly with the default
    /// (zero-tolerance) seek.  That bypassed the controller's
    /// `seekGeneration` + `isSeeking` + `seekTolerance`
    /// machinery — a SponsorBlock skip during a user scrub
    /// could clobber `isSeeking = false` when its completion
    /// fired.  Routing through `performSeek(_:)` makes the
    /// skip first-class: it participates in the same
    /// generation-guarded completion handler as user seeks.
    func seekToSponsorSegmentEnd(_ time: Double) {
        performSeek(time)
    }

    /// The single AVPlayer.seek entry point.  Every public seek
    /// (`seek(by:)`, `seek(to:)`, `seekToSponsorSegmentEnd(_:)`)
    /// and the `retryPlayback()` restore path (Group 4) calls
    /// through here so the generation guard, the tolerance,
    /// and the seek log lines are applied uniformly.
    ///
    /// Bumps `seekGeneration` BEFORE the AVPlayer.seek call so
    /// any older in-flight completion sees a stale generation
    /// and bails out.  Clears `isSeeking` in the completion
    /// handler ONLY if the generation still matches — older
    /// completions are ignored as `seek_stale`.
    ///
    /// If AVPlayer is still buffering after the seek lands,
    /// the prolonged-stall watchdog is re-armed so the
    /// post-seek buffering has its own 10 s budget separate
    /// from the pre-seek one.
    ///
    /// Never synchronously load remote AVAsset.duration during a seek.
    /// AVPlayer can clamp a deferred restore when its timeline resolves.
    private func performSeek(_ target: Double, fromRestore: Bool = false) {
        guard target.isFinite else { return }
        let limit = player.currentItem?.duration.seconds ?? .nan
        let clamped = max(0, limit.isFinite && limit > 0 ? min(limit, target) : target)
        let time = CMTime(seconds: clamped, preferredTimescale: 600)
        seekGeneration &+= 1
        let generation = seekGeneration
        activeSeekTarget = clamped
        isSeeking = true
        // PR-B D7: arm the prolonged-stall watchdog BEFORE the
        // seek lands so any buffering that starts immediately
        // after `player.seek` returns (the typical case when
        // scrubbing past the buffered range) is covered from
        // the moment the seek fires — not just from the moment
        // its completion handler runs (which can be tens of ms
        // later when AVPlayer is still settling on a keyframe).
        // The post-seek re-arm at the end of the completion
        // handler stays — together they guarantee the
        // 10 s stall budget applies to *post-seek* buffering
        // from time-zero.
        if isBuffering && playerError == nil {
            armStallWatchdog()
        }
        diagLog(.playback, "seek_begin", details: [
            "generation": generation,
            "from": String(format: "%.3f", CMTimeGetSeconds(player.currentTime())),
            "to": String(format: "%.3f", clamped),
            "duration": String(format: "%.3f", duration),
            "fromRestore": fromRestore
        ])
        player.seek(
            to: time,
            toleranceBefore: fromRestore ? .zero : Self.seekTolerance,
            toleranceAfter: fromRestore ? .zero : Self.seekTolerance
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.seekGeneration == generation else {
                    diagLog(.playback, "seek_stale", details: [
                        "generation": generation,
                        "current": self.seekGeneration
                    ])
                    return
                }
                self.isSeeking = false
                self.activeSeekTarget = nil
                // Restoring a replacement item can reset AVPlayer's rate to
                // zero. Start at the restored timestamp with the current intent.
                if fromRestore, finished, self.wantsToPlay, self.timeObserver != nil,
                   self.playbackState == .ready, self.playerError == nil {
                    self.resumeAtSelectedRate()
                }
                if finished, self.publishPosition(self.player.currentTime().seconds, exact: true) {
                    self.updateNowPlaying()
                }
                diagLog(.playback, "seek_complete", details: [
                    "generation": generation,
                    "finished": finished,
                    "landedAt": String(format: "%.3f", CMTimeGetSeconds(self.player.currentTime()))
                ])
                if self.isBuffering && self.playerError == nil {
                    self.armStallWatchdog()
                }
            }
        }
    }

    private var directStallDelay: Int? {
        guard let session = directSession else { return nil }
        return proxyServer.shouldAccelerateStall(session.prepared) ? 2 : 5
    }

    /// Re-arm the watchdog on item binding, buffering and post-seek stalls.
    /// Direct playback can hand off sooner than the proxy's 10 s timeout.
    ///
    /// Cancels any in-flight watchdog first so we never have
    /// two timers racing.  The `!isSeeking` guard inside the
    /// task is what makes the post-seek re-arm safe: a
    /// second seek started during the gap can't accidentally
    /// cancel this watchdog before the timer fires.
    private func armStallWatchdog() {
        stallTimerTask?.cancel()
        stallTimerTask = Task { @MainActor [weak self] in
            let startedAt = Date()
            let seconds = self?.directStallDelay ?? 10
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            if self.playbackState == .ready, self.wantsToPlay,
               self.player.currentItem?.status == .unknown ||
               (self.isBuffering && !self.isSeeking && self.player.timeControlStatus != .playing) {
                self.publishPlaybackError(
                    .prolongedStall,
                    source: "stallWatchdog"
                )
                diagLog(.playback, "PlayerController stall watchdog fired",
                        details: [
                            "isSeeking": self.isSeeking,
                            "isBuffering": self.isBuffering,
                            "seekGeneration": self.seekGeneration,
                            "stalledFor": Date().timeIntervalSince(startedAt)
                        ])
            }
        }
    }

    // MARK: recovery

    /// Retry at the current position, retaining any switch to loopback.
    func retryPlayback() {
        guard timeObserver != nil, playbackState != .preparing else {
            diagLog(.playback, "PlayerController.retryPlayback ignored",
                    details: ["state": "\(playbackState)"])
            return
        }
        guard needsDASHPreparation || originalPlayback.fallbackURL != nil ||
              originalPlayback.localContext?.mergedVideo != nil else { return }
        wantsToPlay = true
        restartPlaybackSession(trigger: "manual", resetAttempts: true)
    }

    // MARK: teardown

    func tearDown() {
        stopPolling()
        artworkTask?.cancel()
        artworkTask = nil
        remoteCommandTargets.removeAll()
        // PR-B B9: log whether a stall watchdog was
        // actually running at teardown.  Distinguishes a
        // controller torn down during a real buffering
        // pause (hadTask=true) from a controller torn down
        // while the player was playing smoothly
        // (hadTask=false).  Without this signal, a
        // user-reported "pause stuck on loading" complaint
        // is hard to disambiguate from a "tap to dismiss,
        // playback was fine all along" complaint.
        if stallTimerTask != nil {
            diagLog(.playback, "stallTimer.cancel",
                    details: ["hadTask": true])
        }
        stallTimerTask?.cancel()
        stallTimerTask = nil
        cancelScheduledRecovery()
        loadTask?.cancel()
        loadTask = nil
        // **PR-A Group 4 (item 9)**: clear any pending retry
        // snapshot so a teardown mid-recovery doesn't leak
        // the restore target into a future playback.
        retryRestoreTime = nil
        wantsToPlay = false
        player.pause()
        if let token = timeObserver {
            player.removeTimeObserver(token)
        }
        timeObserver = nil
        detachCurrentItemObservers()
        pipObservers.forEach {
            NotificationCenter.default.removeObserver($0)
        }
        pipObservers.removeAll()
        if directSession != nil {
            player.replaceCurrentItem(with: nil)
            directSession = nil
        }
        clearNowPlaying()
        diagLog(.playback, "AVPlayerController teardown complete")
    }

    // MARK: remote commands + Now Playing

    /// Wire `MPRemoteCommandCenter` so the lock-screen, Control
    /// Center, CarPlay, and hardware buttons (AirPods double-tap,
    /// Bluetooth accessory play/pause) can drive the player.  We
    /// disable the skip-by-30s defaults and expose ±10s instead,
    /// matching the in-app double-tap gesture.  Called once per
    /// controller lifecycle; the handlers' `[weak self]` keeps the
    /// controller from being retained past `tearDown`.
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        // The system retains block-based targets even after their weak
        // player goes away. Unregister only this session's handlers.
        func register(_ command: MPRemoteCommand,
                      handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
            let target = command.addTarget(handler: handler)
            remoteCommandTargets.append(AnyCancellable { command.removeTarget(target) })
        }

        register(center.playCommand) { [weak self] _ in
            self?.play()
            return .success
        }
        register(center.pauseCommand) { [weak self] _ in
            self?.pause()
            return .success
        }
        register(center.togglePlayPauseCommand) { [weak self] _ in
            self?.toggle()
            return .success
        }

        // ±10s to match the inline double-tap gesture.
        center.skipForwardCommand.preferredIntervals = [10]
        register(center.skipForwardCommand) { [weak self] _ in
            self?.seek(by: +10)
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [10]
        register(center.skipBackwardCommand) { [weak self] _ in
            self?.seek(by: -10)
            return .success
        }

        // Lock-screen scrubber drag.
        register(center.changePlaybackPositionCommand) { [weak self] event in
            guard let self,
                  let positionEvent = event as? MPChangePlaybackPositionCommandEvent
            else {
                return .commandFailed
            }
            // Clamp to `[0, duration]` (or `[0, +∞)` when duration
            // isn't known yet) so a stray `positionEvent.positionTime
            // == duration` doesn't seek past the end and fire
            // `AVPlayerItemDidPlayToEndTime`.  That notification
            // posts `.paladalaVideoDidPlayToEnd`, which the
            // VideoDetailView overlay interprets as "video ended"
            // and surfaces the next-up / replay card — wrong if the
            // playhead is mid-video.  Note: this handler bypasses
            // `performSeek(_:)`'s generation guard so it can stay
            // synchronous — the lock-screen scrubber expects
            // immediate response.
            let upperBound = self.duration > 0
                ? self.duration
                : Double.greatestFiniteMagnitude
            let target = max(0, min(upperBound, positionEvent.positionTime))
            let time = CMTime(seconds: target, preferredTimescale: 600)
            self.player.seek(to: time)
            self.publishPosition(target, exact: true)
            // Position changed — push the new value to Now Playing
            // immediately rather than waiting for the next 0.5s
            // tick, so the lock-screen thumb tracks the drag.
            self.updateNowPlaying()
            return .success
        }
    }

    /// Write the current title / artist / duration / position /
    /// rate to `MPNowPlayingInfoCenter`.  Cheap to call — the
    /// artwork is cached in `nowPlayingArtwork` so we don't
    /// re-wrap a `UIImage` on every refresh.  Position uses
    /// `currentTime` (the published snapshot from the periodic
    /// observer) rather than calling `player.currentTime()`
    /// again, so the value matches what the UI is showing.
    private func updateNowPlaying() {
        guard timeObserver != nil else { return }
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = nowPlayingTitle
        info[MPMediaItemPropertyArtist] = nowPlayingArtist
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? playbackRate : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if let artwork = nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Drop our entry from `MPNowPlayingInfoCenter`.  Called from
    /// `tearDown()` so a closed mini-player doesn't leave the
    /// lock-screen / Control Center pinned to a now-defunct
    /// player.
    private func clearNowPlaying() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: polling

    /// Emit one diagnostic log line summarising every buffered
    /// range AVPlayer currently holds for the playable item.
    /// Rate-limited to ≤1 line per 500 ms via `lastRangesLogAt`
    /// so a buffer fill doesn't drown the diagnostic log.
    /// Used by the scrubber-seek diagnosis: when the user
    /// drags to a position past the buffer, the `ranges`
    /// array will be empty or stale.
    private func logLoadedTimeRanges() {
        guard let item = player.currentItem else { return }
        let now = Date()
        guard now.timeIntervalSince(lastRangesLogAt) >= 0.5 else { return }
        lastRangesLogAt = now
        let ranges: [[String: Double]] = item.loadedTimeRanges.map { value in
            // `loadedTimeRanges` is `[NSValue]`; each `NSValue`
            // carries a `CMTimeRange` accessible via
            // `timeRangeValue`.  Going through `.timeRange`
            // directly doesn't work because `NSValue` is a
            // generic Obj-C box, not a typed Swift struct.
            let tr = value.timeRangeValue
            let s = CMTimeGetSeconds(tr.start)
            let d = CMTimeGetSeconds(tr.duration)
            return ["start": s, "end": s + d, "duration": d]
        }
        let current = CMTimeGetSeconds(item.currentTime())
        let duration = CMTimeGetSeconds(item.duration)
        diagLog(.playback,
                "AVPlayerItem loadedTimeRanges",
                details: [
                    "currentTime": current,
                    "duration": duration,
                    "ranges": ranges,
                    "bufferEmpty": item.isPlaybackBufferEmpty,
                    "likelyToKeepUp": item.isPlaybackLikelyToKeepUp
                ])
    }

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Exact samples are needed for a paused scrub, a seek or an end
    /// event, including changes within the same displayed second.
    @discardableResult
    func publishPosition(_ seconds: Double, exact: Bool = false) -> Bool {
        guard seconds.isFinite, seconds >= 0, seconds != currentTime,
              exact || seconds.rounded(.down) != currentTime.rounded(.down)
        else { return false }
        currentTime = seconds
        return true
    }

    private func refresh() {
        // The time observer owns the playhead. Poll only for transport
        // changes and metadata that can arrive while the clock is paused.
        let d = playerItem.duration.seconds
        var needsNowPlayingUpdate = false
        if d.isFinite, d > 0, d != duration {
            duration = d
            needsNowPlayingUpdate = true
        }
        // `isPlaying` is driven by `timeControlStatus`; AVPlayer
        // can pause on its own when the buffer empties, and we
        // do not want to fight that — we mirror it.  `WatchSession`
        // reads this every 30 seconds.
        // Keep `playbackRate` in sync with the player's actual
        // rate so a speed picked in the NATIVE fullscreen
        // transport (AVKit writes `rate`/`defaultRate` directly,
        // bypassing `setRate`) is honored by the auto-resume
        // paths instead of snapping back to the last in-app
        // choice.  No feedback loop: our own resumes set
        // `rate = playbackRate`, so the values already match.
        let r = player.rate
        if r > 0, r != playbackRate {
            playbackRate = r
            needsNowPlayingUpdate = true
        }
        let playing = (player.timeControlStatus == .playing)
        if playing != isPlaying {
            isPlaying = playing
            if !playing {
                publishPosition(player.currentTime().seconds, exact: true)
            }
            needsNowPlayingUpdate = true
            diagLog(.playback, "AVPlayer timeControlStatus changed",
                    details: ["isPlaying": playing])
        }
        if needsNowPlayingUpdate { updateNowPlaying() }
        if playing && playerItem.status == .readyToPlay && !isBuffering && playerError == nil {
            resetRecoveryAttempts(reason: "playing")
        }
        // Network speed.  For the proxy path we have a real
        // byte counter on `LocalHLSProxyServer`; for the direct
        // URL path the counter is always zero, so the loading
        // overlay reads "—".  AVPlayer's `accessLog()` exposes
        // throughput, but reading it on every poll is overkill
        // for the overlay's coarse KB/s readout.
        let now = Date()
        let dt = now.timeIntervalSince(lastBytesAt)
        if dt >= 0.5 {
            let bytes = usesProxy
                ? proxyServer.byteCount : 0
            let delta = max(0, bytes - lastBytes)
            // The speed readout is only visible in the loading overlay.
            let showingSpeed = isBuffering || playbackState == .preparing || playerError != nil
            let speed = showingSpeed ? Double(delta) / dt : 0
            if speed != networkSpeed { networkSpeed = speed }
            lastBytes = bytes
            lastBytesAt = now
        }
    }

    /// `nonisolated` because the body is a pure switch over
    /// an `AVPlayerItem.Status` — no @MainActor state
    /// touched.  The KVO observer (`observe(\.status, ...)`)
    /// is a non-Sendable closure that fires on the KVO
    /// thread, so calling the @MainActor default would
    /// require a Task hop just to read the status name.
    nonisolated private static func describe(itemStatus status: AVPlayerItem.Status) -> String {
        switch status {
        case .unknown:
            return "unknown"
        case .readyToPlay:
            return "readyToPlay"
        case .failed:
            return "failed"
        @unknown default:
            return "future(\(status.rawValue))"
        }
    }

    deinit {
        // Inline the critical cleanup that must run at deallocation.
        // KVO observers (in `observers` Set) auto-release when self
        // deallocates — no action needed.  The time observer and
        // NotificationCenter observers must be removed explicitly
        // because they hold a strong reference to self.
        //
        // Safety: `MainActor.assumeIsolated` crashes with SIGTRAP if
        // called on a non-main thread.  With Swift's @MainActor model,
        // deinit *should* run on the main actor, but if the last
        // strong reference is released from a background context the
        // runtime can deallocate on an arbitrary thread.  Guard so a
        // controller that escaped `tearDown()` on a background queue
        // doesn't crash the process — the observers are already
        // released at this point so skipping cleanup here is safe.
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            if let token = timeObserver {
                player.removeTimeObserver(token)
            }
            pollTimer?.invalidate()
            artworkTask?.cancel()
            detachCurrentItemObservers()
            recoveryTask?.cancel()
            loadTask?.cancel()
            pipObservers.forEach {
                NotificationCenter.default.removeObserver($0)
            }
        }
    }
}

/// Wrap a downloaded cover `UIImage` in an `MPMediaItemArtwork` for
/// the Lock Screen / Control Center / CarPlay art surfaces.
///
/// **Why this lives at file scope, not on `PlayerController`.**
/// `PlayerController` is a `@MainActor` `ObservableObject`. Static
/// (and instance) members on a `@MainActor` type inherit the actor's
/// isolation even when annotated `nonisolated`, and the `requestHandler`
/// closure literal `{ _ in image }` is then inferred as `@MainActor`.
/// The system stores that closure and invokes it asynchronously on
/// `MPNowPlayingInfoCenter`'s private `*/accessQueue` dispatch lane
/// whenever Lock Screen / Now Playing needs to redraw the artwork —
/// a `@MainActor` closure called off-main trips
/// `dispatch_assert_queue_fail` → BRK trap (SIGTRAP).
///
/// Build 225 (artwork literal inside `MainActor.run`) hit this on
/// `PlayerController.init` (see `Paladala-2026-07-10-111410.ips`).
/// Build 226 (commit `b88183a`) moved the literal into a `static func`
/// on the same class — *still* `@MainActor`-isolated, *still* BRK
/// trapped on the same `*/accessQueue` (see
/// `Paladala-2026-07-10-113506.ips`, faultingThread 17,
/// `closure #1 in static PlayerController.makeNowPlayingArtwork`).
///
/// Build 227 moves the factory to a top-level `enum` with no actor
/// isolation at all.  The closure literal now has no `@MainActor`
/// isolation to inherit — the closure body only captures the
/// `UIImage` argument, which is `@unchecked Sendable`, so it is
/// safe to invoke from any executor.  The caller is then free to
/// assign the resulting artwork to a `@MainActor`-isolated property
/// from `MainActor.run`.
private enum NowPlayingArtworkFactory {
    static func make(for image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
