import AVKit
import SwiftUI

struct LiveRoomsView: View {
    let repository: PaladalaRepository

    @StateObject private var model = LiveViewModel()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var columns: [GridItem] {
        if horizontalSizeClass == .regular {
            return Array(
                repeating: GridItem(.flexible(), spacing: PaladalaTheme.Spacing.section, alignment: .top),
                count: 2
            )
        }
        return [GridItem(.flexible(), alignment: .top)]
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: PaladalaTheme.Spacing.m) {
                if let error = model.errorMessage {
                    ErrorBanner(message: error)
                }
                if model.isLoading && model.rooms.isEmpty {
                    // Skeleton grid mirrors the live room card
                    // shape so the cross-fade from loading to
                    // loaded does not shift layout.
                    SkeletonGrid(
                        columns: horizontalSizeClass == .regular ? 2 : 1,
                        columnSpacing: PaladalaTheme.Spacing.section,
                        rowSpacing: PaladalaTheme.Spacing.section
                    )
                    .padding(.top, PaladalaTheme.Spacing.xs)
                } else if model.rooms.isEmpty {
                    ContentUnavailableView {
                        Label(model.errorMessage == nil ? "暫無直播間" : "直播間列表暫不可用", systemImage: "play.tv")
                    } description: {
                        Text(model.errorMessage == nil
                             ? "稍後再來，下拉重新整理試試。"
                             : "Bilibili 未返回公開的直播列表。")
                    } actions: {
                        Button {
                            Haptics.tap()
                            Task { await model.load(repository: repository) }
                        } label: {
                            Label("重試", systemImage: "arrow.clockwise")
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else {
                    LazyVGrid(columns: columns, spacing: PaladalaTheme.Spacing.section) {
                        ForEach(model.rooms) { room in
                            LiveRoomCard(room: room)
                        }
                    }
                    .paladalaGlassGroup()
                }
            }
            .padding(PaladalaTheme.Spacing.content)
        }
        .paladalaBackdrop()
        .scrollIndicators(.hidden)
        .paladalaTabTitle(.live)
        .navigationDestination(for: LiveRoute.self) { route in
            switch route {
            case .room(let room):
                LivePlayerView(room: room, repository: repository)
            }
        }
        .task {
            await model.load(repository: repository)
        }
        .refreshable {
            Haptics.medium()
            await model.load(repository: repository)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    Task { await model.load(repository: repository) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("重新整理直播間")
            }
        }
    }
}

/// Live-room playback surface.  Resolves the playback URLs on
/// appear (one network round-trip to `getRoomPlayInfo`) and
/// drives AVKit's `VideoPlayer` (a `AVPlayerViewController` in
/// SwiftUI clothing) with the HLS URL.  AVPlayer can only
/// consume HLS — the FLV path was previously handled by VLC
/// but is no longer supported, so the format toggle was
/// dropped from the toolbar.
private struct LivePlayerView: View {
    let room: BiliLiveRoom
    let repository: PaladalaRepository

    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var miniPlayerStore: MiniPlayerStore
    @State private var playback: BiliLivePlayback?
    @State private var errorMessage: String?
    /// Created lazily once `playback` is loaded, because the
    /// controller's init needs the active stream URL.
    @State private var controller: PlayerController?
    @State private var playerError: PlayerPlaybackError?
    @State private var requestedQuality = 10000
    @State private var loadRevision = 0

    var body: some View {
        ZStack {
            PaladalaTheme.pageBackground.ignoresSafeArea()
            VStack(spacing: PaladalaTheme.Spacing.section) {
                playerSurface
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16 / 9, contentMode: .fit)
                metadataPanel
                    .padding(.horizontal, PaladalaTheme.Spacing.content)
            }
            playerErrorOverlay
        }
        .navigationTitle(room.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let playback, !playback.acceptQn.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    qualityMenu(playback: playback)
                }
            }
        }
        // SwiftUI cancels both an initial resolution and a quality switch
        // when a newer request replaces it or the room disappears.
        .task(id: loadRevision) {
            await loadPlayback(quality: requestedQuality)
        }
        .onAppear {
            // Start the Live Activity banner as soon as
            // the user lands on the live room. The
            // coordinator is a no-op on devices / iOS
            // versions that don't support ActivityKit, so
            // wrapping it in `if #available` is enough to
            // keep the iOS 17 floor clean.
            if #available(iOS 16.1, *) {
                LiveActivityCoordinator.shared.start(for: room)
            }
        }
        .onDisappear {
            releaseController()
            if #available(iOS 16.1, *) {
                LiveActivityCoordinator.shared.end()
            }
        }
    }

    @ViewBuilder
    private var playerSurface: some View {
        if let controller {
            // `VideoPlayer` wraps `AVPlayerViewController` and
            // gives the live room a system-standard HLS
            // transport (play / pause / time labels / AirPlay /
            // PiP).  The `AVPlayer` is the shared one on
            // `PlayerController`, so toggling between this
            // surface and any future fullscreen view keeps
            // playback continuous.
            VideoPlayer(player: controller.player)
                .onReceive(controller.$playerError.removeDuplicates()) { error in
                    if playerError != error { playerError = error }
                }
        } else if let errorMessage {
            ContentUnavailableView {
                Label("無法播放該直播間", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("重試") { loadRevision += 1 }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Recovery surface shown when `PlayerController` flags a
    /// playback error (live CDN 403, item decode failure, 10s
    /// stall, etc.).  Branched on the `RecoveryAction` so a
    /// 403 lands on the login sheet instead of retrying the
    /// same dead request.
    @ViewBuilder
    private var playerErrorOverlay: some View {
        if let error = playerError {
            ContentUnavailableView {
                Label(error.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.message)
            } actions: {
                Button {
                    Haptics.tap()
                    switch error.recoveryAction {
                    case .signInAgain:
                        router.openLogin()
                    case .retryPlayback, .retrySeek:
                        controller?.retryPlayback()
                    }
                } label: {
                    Label(error.recoveryAction.buttonLabel,
                          systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(PaladalaGlassButtonStyle(materialDesign: .liquidGlass))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
    }

    private var metadataPanel: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
            Text(room.title)
                .font(PaladalaTheme.FontRole.headline)
            HStack(spacing: PaladalaTheme.Spacing.s) {
                Text(room.hostName)
                Text("·")
                Text(room.areaName)
            }
            .font(PaladalaTheme.FontRole.labelMono)
            .foregroundStyle(.secondary)
            HStack(spacing: PaladalaTheme.Spacing.xs) {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text("\(room.viewerCount.compactCount) watching")
                    .font(PaladalaTheme.FontRole.labelMono)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(PaladalaTheme.Spacing.content)
        .paladalaCardSurface(.liquidGlass)
    }

    /// Bilibili live qn ladder → display name. Only the standard
    /// five steps get a friendly label; anything else renders as
    /// the raw integer (rooms occasionally publish test ladders).
    private func liveQnLabel(_ qn: Int) -> String {
        switch qn {
        case 10000: return "原畫"
        case 400: return "藍光"
        case 250: return "超清"
        case 150: return "高清"
        case 80: return "流暢"
        default: return "\(qn)"
        }
    }

    /// Live quality menu — re-resolves the room at the picked qn
    /// and swaps the controller, so a congested 原畫 edge can be
    /// stepped down to 藍光/超清 without leaving the room.
    private func qualityMenu(playback: BiliLivePlayback) -> some View {
        Menu {
            ForEach(playback.acceptQn, id: \.self) { qn in
                Button {
                    guard qn != playback.currentQn else { return }
                    Haptics.tap()
                    requestedQuality = qn
                    loadRevision += 1
                } label: {
                    if qn == playback.currentQn {
                        Label(liveQnLabel(qn), systemImage: "checkmark")
                    } else {
                        Text(liveQnLabel(qn))
                    }
                }
            }
        } label: {
            Label(liveQnLabel(playback.currentQn), systemImage: "slider.horizontal.3")
        }
    }

    private func releaseController() {
        if let controller {
            miniPlayerStore.unregisterExternalController(controller)
            controller.tearDown()
        }
        controller = nil
        playerError = nil
    }

    private func loadPlayback(quality: Int) async {
        guard !Task.isCancelled else { return }
        releaseController()
        playback = nil
        errorMessage = nil
        do {
            let resolved = try await repository.livePlayback(for: room, qn: quality)
            try Task.checkCancellation()
            playback = resolved
            guard let hlsURL = resolved.hlsURL else {
                errorMessage = "該直播間僅提供 FLV 串流，AVPlayer 暫不支援。"
                return
            }
            let proxyURL = try? await LocalHLSProxyServer.shared.serveLive(playback: resolved)
            // A cancelled proxy setup must never fall back to an audible
            // direct stream after the user has already left the room.
            try Task.checkCancellation()
            let stream = BiliPlayback(dash: nil, fallbackURL: proxyURL ?? hlsURL, referer: resolved.referer)
            let newController = PlayerController(playback: stream)
            controller = newController
            miniPlayerStore.registerExternalController(newController)
        } catch {
            guard !Task.isCancelled, !AppErrorDescriptor.isCancellation(error) else { return }
            errorMessage = "直播間地址解析失敗：\(error.localizedDescription)"
        }
    }
}
