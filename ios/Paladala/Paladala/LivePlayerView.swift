import AVKit
import SwiftUI

/// The route stays at a single depth while the viewer switches rooms.
struct LivePlayerView: View {
    let repository: PaladalaRepository
    @ObservedObject var directory: LiveViewModel

    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var miniPlayerStore: MiniPlayerStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.displayScale) private var displayScale

    @State private var room: BiliLiveRoom
    @State private var playback: BiliLivePlayback?
    @State private var controller: PlayerController?
    @State private var failure: LiveFailure?
    @State private var requestedQuality = 10000
    @State private var loadRevision = 0

    init(room: BiliLiveRoom, repository: PaladalaRepository, directory: LiveViewModel) {
        _room = State(initialValue: room)
        self.repository = repository
        self.directory = directory
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = VideoDetailLayout(
                viewport: geometry.size, aspectRatio: 16 / 9,
                regularWidth: horizontalSizeClass == .regular, displayScale: displayScale
            )
            // Keep AVKit mounted across rotation, Split View and window resizing.
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    playerSurface
                        .frame(width: layout.playerWidth, height: layout.playerHeight)
                        .clipped()
                    if layout.panelWidth == 0 || layout.showsInfoBelowPlayer {
                        panel(showInfo: true, showRooms: layout.panelWidth == 0)
                    }
                }
                .frame(width: layout.columnWidth)
                if layout.panelWidth > 0 {
                    panel(showInfo: !layout.showsInfoBelowPlayer, showRooms: true)
                        .frame(width: layout.panelWidth)
                        .background(Color(uiColor: .secondarySystemBackground))
                }
            }
            .padding(.top, layout.topInset)
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .navigationTitle(room.hostName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(verticalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let playback, !playback.acceptQn.isEmpty {
                    qualityMenu(playback)
                }
                ShareLink(item: room.shareURL, subject: Text(room.title)) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享直播間")
            }
        }
        .task(id: loadRevision) { await loadPlayback() }
        .task {
            // The Home shortcut may push this destination before the live tab loads.
            if !directory.didLoad { await directory.load(repository: repository) }
        }
        .onDisappear {
            releaseController()
            LiveActivityCoordinator.shared.end()
        }
    }

    private var playerSurface: some View {
        ZStack {
            Color.black
            if let controller {
                VideoPlayer(player: controller.player)
                    .onReceive(controller.$playerError.removeDuplicates()) { error in
                        let next = error.map {
                            LiveFailure(title: $0.title, message: $0.message, action: $0.recoveryAction)
                        }
                        if failure != next { failure = next }
                    }
            } else {
                FeedCoverImage(url: room.coverURL)
                    .overlay(.black.opacity(failure == nil ? 0.56 : 0))
                    .accessibilityHidden(true)
                if failure == nil {
                    ProgressView("正在連接直播間…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            if let failure {
                LiveFailureView(failure: failure) {
                    Haptics.tap()
                    if failure.action == .signInAgain {
                        router.isLoginSheetPresented = true
                    } else {
                        loadRevision += 1
                    }
                }
                .onChange(of: router.isLoginSheetPresented) { _, presented in
                    if !presented && failure.action == .signInAgain { loadRevision += 1 }
                }
            }
        }
    }

    private func panel(showInfo: Bool, showRooms: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if showInfo {
                    LiveRoomInfo(room: room, showLiveBadge: controller != nil && failure == nil)
                }
                if showRooms {
                    if showInfo { Divider() }
                    LiveRoomSwitcher(directory: directory, currentID: room.id, select: switchRoom) {
                        Task { await directory.load(repository: repository) }
                    }
                }
            }
            .padding(PaladalaTheme.Spacing.content)
        }
        .id(room.id)
    }

    private func switchRoom(to next: BiliLiveRoom) {
        guard next.id != room.id else { return }
        Haptics.selection()
        releaseController()
        room = next
        requestedQuality = 10000
        loadRevision += 1
        LiveActivityCoordinator.shared.end()
    }

    private func qualityMenu(_ playback: BiliLivePlayback) -> some View {
        Menu {
            Picker("畫質", selection: Binding(
                get: { playback.currentQn },
                set: { qn in
                    guard qn != playback.currentQn || failure != nil else { return }
                    Haptics.selection()
                    requestedQuality = qn
                    loadRevision += 1
                }
            )) {
                ForEach(playback.acceptQn, id: \.self) { qn in Text(qualityName(qn)).tag(qn) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(qualityName(playback.currentQn))
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
        }
        .accessibilityLabel("直播畫質")
        .accessibilityValue(qualityName(playback.currentQn))
    }

    private func qualityName(_ qn: Int) -> String {
        switch qn {
        case 30000: "杜比"
        case 20000: "4K"
        case 15000: "2K"
        case 10000: "原畫"
        case 400: "藍光"
        case 250: "超清"
        case 150: "高清"
        case 80: "流暢"
        default: String(qn)
        }
    }

    private func releaseController(keepQualities: Bool = false) {
        if let controller {
            miniPlayerStore.unregisterExternalController(controller)
            controller.tearDown()
        }
        controller = nil
        if !keepQualities { playback = nil }
        failure = nil
    }

    private func loadPlayback() async {
        guard !Task.isCancelled else { return }
        // Keep the last ladder available if a new quality fails to resolve.
        let startingRoom = playback == nil
        releaseController(keepQualities: true)
        do {
            let resolved = try await repository.livePlayback(for: room, qn: requestedQuality)
            try Task.checkCancellation()
            guard let hlsURL = resolved.hlsURL else {
                let reason = resolved.flvURL == nil
                    ? "目前沒有可播放的直播訊號，主播可能已下播。"
                    : "這個直播間只提供 FLV 串流，暫時無法播放。"
                failure = LiveFailure(title: "無法播放直播", message: reason)
                return
            }
            let proxyURL = try? await LocalHLSProxyServer.shared.serveLive(playback: resolved)
            // Never bind a direct stream for a discarded room or quality.
            try Task.checkCancellation()
            let stream = BiliPlayback(dash: nil, fallbackURL: proxyURL ?? hlsURL, referer: resolved.referer)
            let next = PlayerController(playback: stream)
            playback = resolved
            controller = next
            miniPlayerStore.registerExternalController(next)
            if startingRoom { LiveActivityCoordinator.shared.start(for: room) }
        } catch {
            guard !Task.isCancelled, let error = AppErrorDescriptor.describe(error) else { return }
            failure = LiveFailure(title: error.title, message: error.message,
                                  action: error.kind == .authentication ? .signInAgain : .retryPlayback)
        }
    }
}

private struct LiveRoomInfo: View {
    let room: BiliLiveRoom
    let showLiveBadge: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if showLiveBadge { LiveBadge() }
                Label("\(room.popularity) 人氣", systemImage: "flame.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(room.title)
                .font(.title3.bold())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let mid = room.hostID, mid > 0 {
                NavigationLink(value: UPProfileRoute.up(mid: mid)) {
                    identity
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .accessibilityHint("查看主播主頁")
            } else {
                identity
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var identity: some View {
        HStack(spacing: 10) {
            LiveHostAvatar(room: room, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(room.hostName).font(.headline)
                    if let id = room.hostID, id > 0 {
                        Image(systemName: "chevron.forward")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                Text([room.areaName, "房間號 \(room.id)"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
            .multilineTextAlignment(.leading)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct LiveRoomSwitcher: View {
    @ObservedObject var directory: LiveViewModel
    let currentID: Int
    let select: (BiliLiveRoom) -> Void
    let refresh: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack {
            Text("更多直播").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            if directory.isLoading {
                ProgressView().controlSize(.small)
            } else {
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }
                .accessibilityLabel("重新整理其他直播")
            }
        }
        let others = directory.rooms.filter { $0.id != currentID }
        if let error = directory.errorMessage {
            Text(error).foregroundStyle(.secondary)
        } else if others.isEmpty && !directory.isLoading {
            Text("暫無其他直播").foregroundStyle(.secondary)
        }
        ForEach(others) { other in
            Button { select(other) } label: {
                HStack(alignment: .top, spacing: 12) {
                    LiveRoomCover(room: other, style: .compact)
                        .frame(width: 126)
                        .dynamicTypeSize(...DynamicTypeSize.large)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(other.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        Text([other.hostName, other.areaName].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PaladalaPressBounceButtonStyle())
            .accessibilityLabel(other.liveDescription)
            .accessibilityHint("切換直播間")
            .accessibilityIdentifier("live.switch.\(other.id)")
        }
    }
}

private struct LiveFailure: Equatable {
    let title: String
    let message: String
    var action: RecoveryAction = .retryPlayback
}

private struct LiveFailureView: View {
    let failure: LiveFailure
    let recover: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            message
            ScrollView { message }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.82))
    }

    private var message: some View {
        VStack(spacing: 8) {
            Text(failure.title).font(.headline)
            Text(failure.message).font(.subheadline).foregroundStyle(.white.opacity(0.85))
            Button(failure.action.buttonLabel, action: recover)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(12)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }
}

#Preview("直播訊號中斷") {
    LiveFailureView(failure: LiveFailure(title: "播放中斷", message: L10n.live.networkError)) {}
        .aspectRatio(16 / 9, contentMode: .fit)
}
