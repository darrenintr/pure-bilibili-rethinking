import Combine
import Foundation

/// Owns the inline session across child-route visits and native PiP.
/// Live rooms and episodes register their own controllers for shared
/// keyboard and menu commands. Progress belongs to the player surface.
@MainActor
final class MiniPlayerStore: ObservableObject {
    @Published private(set) var currentVideo: BiliVideo?
    @Published private(set) var controller: PlayerController?

    var isPlaybackActive: Bool {
        guard let controller else { return false }
        return controller.isPlaying || controller.isBuffering
    }

    var canSeek: Bool { (controller?.duration ?? 0) > 0 }

    private var watchSession: WatchSession?
    private var cancellables: Set<AnyCancellable> = []
    /// The route that currently owns the surface. A disappearing old
    /// detail view must never pause a newer attachment.
    private var inlineOwner: UUID?
    private var resumeOnAttach = false
    private var pendingPlayback: BiliPlayback?
    /// Whether a detail view currently owns the inline surface.
    /// Drives end-of-PiP teardown: when PiP stops and no inline
    /// view is attached, the session has nowhere to go back to.
    @Published private var inlineAttached = false

    /// Whether playback has any visible surface right now — the
    /// inline detail player or an active PiP window.  The macOS
    /// menu-bar playback commands gate on this: after leaving the
    /// detail page the controller is *retained* (paused) so a
    /// child-route round trip can resume, and without this gate
    /// the menu's Play item would restart audio with no player
    /// on screen.
    var hasVisiblePlayerSurface: Bool {
        inlineAttached || (controller?.isPictureInPictureActive ?? false)
    }
    private var controllerBoundAt = Date.distantPast

    func controller(for video: BiliVideo) -> PlayerController? {
        guard let currentVideo, currentVideo.id == video.id,
              currentVideo.cid == video.cid else { return nil }
        return controller
    }

    /// Reuse the original source when SwiftUI remounts the same part.
    /// Only a genuine re-open of an old, detached stream needs fresh URLs.
    func continuingPlayback(for video: BiliVideo) -> BiliPlayback? {
        guard video.cid > 0, let controller = controller(for: video),
              controller.playbackState == .ready || controller.playbackState == .preparing,
              inlineAttached || Date().timeIntervalSince(controllerBoundAt) < 1800,
              pendingPlayback?.localContext == nil else { return nil }
        return pendingPlayback
    }

    func bind(
        video: BiliVideo, playback: BiliPlayback, repository: PaladalaRepository,
        owner: UUID, preferredRate: Float
    ) {
        let previous = controller(for: video)
        if let previous, let pendingPlayback,
           pendingPlayback == playback ||
            (pendingPlayback.contentIdentity == playback.contentIdentity &&
             (inlineAttached || Date().timeIntervalSince(controllerBoundAt) < 1800)) {
            inlineOwner = owner
            // AVKit controls the transport while attached. Rebinding must
            // neither resume a user pause nor replay a completed item.
            if !inlineAttached {
                inlineAttached = true
                if resumeOnAttach { previous.resumeIfNotFinished() }
                resumeOnAttach = false
            }
            return
        }

        // A quality change or source refresh may really require a new
        // proxy. Carry over the exact position only within the same part.
        let position = previous?.continuationTime ?? 0
        let play = previous.map { inlineAttached ? $0.transportIsActive : resumeOnAttach } ?? true
        teardownController()
        let newController = PlayerController(playback: playback, video: video)
        if preferredRate != 1 { newController.setRate(preferredRate) }
        if !play { newController.pause() }
        if position > 0 { newController.seek(to: position) }
        controller = newController
        inlineOwner = owner
        currentVideo = video
        pendingPlayback = playback

        observeCommands(for: newController)

        // Start the history reporter. WatchSession reads
        // `currentTime` and `isPlaying` from the controller every
        // 30 seconds.
        inlineAttached = true
        controllerBoundAt = Date()

        // When PiP ends and no inline view is attached, the
        // session has nowhere to surface — tear it down rather
        // than leaking a paused controller forever.
        cancellables.insert(
            newController.$isPictureInPictureActive
                .removeDuplicates()
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self, weak newController] active in
                    guard let self, !active, !self.inlineAttached else { return }
                    guard let newController, self.controller === newController,
                          !newController.isPictureInPictureActive else { return }
                    diagLog(.playback, "PlaybackStore: PiP ended without inline → teardown")
                    self.teardownController()
                }
        )

        let session = WatchSession(
            repository: repository,
            aid: video.aid,
            cid: video.cid,
            getCurrentSeconds: { [weak newController] in newController?.currentTime ?? 0 },
            isActive: { [weak newController] in newController?.isPlaying ?? false }
        )
        session.start(at: position)
        watchSession = session
        diagLog(.playback, "MiniPlayerStore.bind: created new controller", details: ["videoID": video.id])
    }

    /// Refresh menu state without subscribing to playhead updates.
    private func observeCommands(for controller: PlayerController) {
        controller.$requestedRate
            .combineLatest(controller.$fastForwardUnavailable)
            .removeDuplicates(by: ==)
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        controller.$isPlaying
            .combineLatest(controller.$isBuffering, controller.$duration, controller.$isPictureInPictureActive)
            .map { playing, buffering, duration, pip in
                (playing || buffering, duration > 0, pip)
            }
            .removeDuplicates(by: ==)
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// Register a playback controller owned by a surface outside
    /// the store — bangumi episodes and live rooms build their
    /// own `PlayerController` today.  Registration lets the macOS
    /// menu-bar playback commands (and any future unified control
    /// surface) drive them exactly like regular video sessions.
    /// Whatever the store currently holds is torn down first:
    /// two audible playbacks must never coexist.
    func registerExternalController(_ newController: PlayerController) {
        teardownController()
        controller = newController
        currentVideo = nil
        pendingPlayback = nil
        inlineAttached = true
        controllerBoundAt = Date()
        observeCommands(for: newController)
        diagLog(.playback, "PlaybackStore.registerExternalController")
    }

    /// Drop the registration when the owning surface closes —
    /// but only if the store still points at that same controller,
    /// so a late closePgcPlayer can't clobber a newer session.
    func unregisterExternalController(_ old: PlayerController) {
        guard controller === old else { return }
        controller = nil
        currentVideo = nil
        pendingPlayback = nil
        inlineAttached = false
        cancellables.removeAll()
        diagLog(.playback, "PlaybackStore.unregisterExternalController")
    }

    func detachInline(owner: UUID? = nil) {
        guard inlineOwner == owner, inlineAttached else { return }
        // Leaving the detail page never leaves visible or audible
        // playback behind, but the session is retained so a
        // child-route round trip (creator profile, replies) comes
        // back to exactly where the user left off instead of
        // restarting at zero and overwriting the saved position.
        // The controller is torn down when a different video
        // binds, or when PiP ends without the inline view
        // reclaiming the session.
        guard let controller else { return }
        resumeOnAttach = controller.transportIsActive
        inlineAttached = false
        if controller.isPictureInPictureActive {
            // PiP owns the surface now — keep the player running
            // or the floating window freezes mid-playback.
            diagLog(.playback, "PlaybackStore.detachInline: PiP active, keep running")
            return
        }
        diagLog(.playback, "PlaybackStore.detachInline: pause + retain")
        // Controller-level pause clears `wantsToPlay` — pausing the
        // raw player would leave the intent set, and a still-loading
        // item would then auto-start (audibly!) after the user has
        // already left the page.
        controller.pause()
    }

    private func teardownController() {
        watchSession?.stop()
        watchSession = nil
        cancellables.removeAll()
        controller?.tearDown()
        controller = nil
        inlineOwner = nil
        resumeOnAttach = false
        inlineAttached = false
        currentVideo = nil
        pendingPlayback = nil
    }

}
