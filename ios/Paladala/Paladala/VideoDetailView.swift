import AVFoundation
import SwiftUI
import UIKit

/// The available scene controls windowed iPad, Split View and Catalyst
/// sizing. AVKit keeps the image aspect-fit inside
/// the full-width transport so even vertical media has usable controls.
struct VideoDetailLayout {
    let columnWidth: CGFloat
    let playerInset: CGFloat
    let playerWidth: CGFloat
    let playerHeight: CGFloat
    let panelWidth: CGFloat
    let showsInfoBelowPlayer: Bool
    let tabletLandscape: Bool
    let topInset: CGFloat

    init(viewport: CGSize, aspectRatio: CGFloat, regularWidth: Bool, displayScale: CGFloat) {
        let width = max(0, viewport.width)
        let height = max(0, viewport.height)
        let aspect = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 16.0 / 9
        let wide = regularWidth && width >= 900
        let landscape = width >= 640 && width >= height * 1.45
        // Portrait media needs less horizontal room. Give that space to
        // the list while keeping the native transport usable in small windows.
        let portraitWeight = min(1, max(0, (16.0 / 9 - aspect) / (16.0 / 9 - 9.0 / 16)))
        let wideLandscape = wide && width > height
        tabletLandscape = wideLandscape && height >= 520
        // One inset sets both player margins and the far edge of the sidebar.
        // The thumbnails start at the column boundary, with no second inset.
        playerInset = wideLandscape ? (width < 1100 ? 18 : 24) : min(width / 2, 2 / max(1, displayScale))
        topInset = tabletLandscape ? 8 : 0
        if tabletLandscape {
            let contentWidth = min(410, max(304, (width * (0.305 + 0.05 * portraitWeight)).rounded()))
            panelWidth = contentWidth + playerInset
        } else {
            let sidebar = (width * (0.36 + 0.08 * portraitWeight)).rounded()
            panelWidth = wide || landscape ? min(480, max(300, sidebar)) : 0
        }
        columnWidth = width - panelWidth
        playerWidth = max(0, columnWidth - 2 * playerInset)
        showsInfoBelowPlayer = panelWidth > 0 && height >= 520
        let naturalHeight = playerWidth / aspect
        if panelWidth == 0 {
            // Keep room for the tabs and a readable portion of the list,
            // including when the software keyboard shortens the window.
            playerHeight = min(naturalHeight, height * 0.56, max(height * 0.3, height - 212))
        } else if tabletLandscape {
            playerHeight = min(naturalHeight, height - topInset - min(224, height * 0.34))
        } else if showsInfoBelowPlayer {
            playerHeight = min(naturalHeight, height * 0.74)
        } else {
            // A short landscape window puts all secondary content beside playback.
            playerHeight = height
        }
    }
}

private extension EnvironmentValues {
    @Entry var tabletVideoLandscape = false
}

enum VideoDetailSection: Hashable {
    case info, comments, recommendations

    static func visible(selection: Self?, includesInfo: Bool, preferComments: Bool) -> Self {
        if includesInfo { return selection ?? .info }
        if let selection, selection != .info { return selection }
        return preferComments ? .comments : .recommendations
    }
}

private extension VideoDetailViewModel {
    var displayedCommentCount: Int {
        max(comments.count, commentsTotalCount > 0 ? commentsTotalCount : detail.replyCount)
    }
}

private struct DetailSectionBar: View {
    let includesInfo: Bool
    let selection: VideoDetailSection
    let commentCount: Int
    let hasRecommendations: Bool
    @Binding var autoPlayNext: Bool
    let select: (VideoDetailSection) -> Void
    @Environment(\.tabletVideoLandscape) private var tabletLandscape
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Namespace private var underline

    var body: some View {
        HStack(spacing: tabletLandscape ? 18 : 0) {
            if tabletLandscape {
                tab(.recommendations, "推薦", id: "videoDetail.recommendations")
                tab(.comments, "評論", id: "videoDetail.comments")
                Spacer(minLength: 0)
                if selection == .recommendations, hasRecommendations, !typeSize.isAccessibilitySize {
                    Toggle("連播", isOn: $autoPlayNext)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .tint(Color.accentColor)
                        .fixedSize()
                        .accessibilityLabel("自動播放下一部")
                }
            } else {
                if includesInfo { tab(.info, "簡介", id: "videoDetail.info") }
                tab(.comments, "評論", id: "videoDetail.comments")
                tab(.recommendations, "推薦", id: "videoDetail.recommendations")
            }
        }
        .frame(maxWidth: 520)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selection)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            if !tabletLandscape { Divider() }
        }
    }

    private func tab(_ section: VideoDetailSection, _ title: LocalizedStringKey, id: String) -> some View {
        let active = selection == section
        return Button {
            Haptics.selection()
            select(section)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .font((tabletLandscape ? Font.headline : .subheadline).weight(active ? .bold : .medium))
                if section == .comments, commentCount > 0, !typeSize.isAccessibilitySize {
                    ViewThatFits(in: .horizontal) {
                        if active { Text(commentCount.formatted()).fixedSize() }
                        Text(commentCount.compactCount).minimumScaleFactor(0.8)
                    }
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
                }
            }
            .foregroundStyle(active ? (tabletLandscape ? Color.primary : Color.accentColor) : .secondary)
            .padding(.vertical, PaladalaTheme.Spacing.s)
            .frame(minWidth: 44, maxWidth: tabletLandscape ? nil : .infinity, minHeight: 46)
            .overlay(alignment: .bottom) {
                if active {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 26, height: 3)
                        .matchedGeometryEffect(id: "selection", in: underline)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(section == .comments && commentCount > 0 ? commentCount.formatted() : "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// Playback facts are separate from actions so the last button never
/// disappears off the trailing edge of a compact window.
private struct VideoMetadata: View {
    let video: BiliVideo

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: PaladalaTheme.Spacing.l) { facts }
                .fixedSize()
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) { facts }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    @ViewBuilder private var facts: some View {
        fact("播放", symbol: "play.fill", value: video.viewCount.compactCount)
        fact("彈幕", symbol: "text.bubble", value: video.danmakuCount.compactCount)
        if video.duration > 0 {
            fact("時長", symbol: "clock", value: video.duration.mmss)
        }
    }

    private func fact(_ name: String, symbol: String, value: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.small)
            Text(value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }
}

private struct VideoActionsBar: View {
    @ObservedObject var model: VideoDetailViewModel
    let repository: PaladalaRepository
    @EnvironmentObject private var auth: AuthStore
    @EnvironmentObject private var router: AppRouter
    @State private var liked: Bool?
    @State private var updatingLike = false
    @State private var saving = false
    @State private var saved = false
    @State private var folders: [FavoriteFolderSummary] = []
    @State private var pickingFolder = false
    @State private var failure: String?

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.tabletVideoLandscape) private var tabletLandscape
    private var video: BiliVideo { model.detail }

    var body: some View {
        actions
            .accessibilityIdentifier("videoDetail.statistics")
            .task(id: auth.activeAccount?.mid) {
                liked = nil
                saved = false
                guard auth.isLoggedIn else { return }
                let initial = try? await repository.isVideoLiked(video: video)
                guard !Task.isCancelled, !updatingLike, liked == nil else { return }
                liked = initial
            }
            .alert("操作失敗", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button(L10n.common.done, role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
            .overlay {
                if let toast = model.coinToast {
                    CoinToastBanner(text: toast)
                        .allowsHitTesting(false)
                        .task(id: toast) {
                            do { try await Task.sleep(for: .milliseconds(1800)) } catch { return }
                            model.clearCoinToast()
                        }
                }
            }
            .onChange(of: auth.activeAccount?.mid) { _, _ in
                pickingFolder = false
                folders.removeAll()
            }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if typeSize.isAccessibilitySize {
                VStack(spacing: 6) {
                    likeButton
                    favoriteButton
                }
                VStack(spacing: 6) {
                    coinButton
                    shareButton
                }
            } else {
                likeButton
                coinButton
                favoriteButton
                shareButton
            }
        }
        .buttonStyle(PaladalaPressBounceButtonStyle())
        .menuStyle(.button)
    }

    private var likeButton: some View {
        Button(action: toggleLike) {
            metric(liked == true ? "取消按讚" : "按讚", liked == true ? "hand.thumbsup.fill" : "hand.thumbsup",
                   video.likeCount.compactCount, active: liked == true)
        }
        .disabled(updatingLike)
        .accessibilityIdentifier("videoDetail.like")
    }

    @ViewBuilder private var shareButton: some View {
        if let url = video.shareURL {
            ShareLink(item: url, subject: Text(video.title)) {
                metric("分享", "square.and.arrow.up", video.shareCount?.compactCount)
            }
            .accessibilityIdentifier("videoDetail.share")
        } else if let count = video.shareCount {
            metric("分享", "square.and.arrow.up", count.compactCount)
                .opacity(0.55)
        }
    }

    private func metric(_ name: String, _ symbol: String, _ value: String?, active: Bool = false) -> some View {
        let inline = tabletLandscape && !typeSize.isAccessibilitySize
        let layout = inline ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 5))
        return layout {
            Image(systemName: symbol)
                .font(inline ? .body.weight(.medium) : .title3.weight(.medium))
                .frame(minHeight: 24)
            Text(value ?? name)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(active ? Color.accentColor : .primary)
        .padding(.vertical, 6)
        .padding(.horizontal, inline ? 12 : 0)
        .background {
            if inline {
                Capsule().fill(active ? Color.accentColor.opacity(0.12) : Color(uiColor: .quaternarySystemFill))
            }
        }
        .frame(maxWidth: inline ? nil : .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(value ?? "")
    }

    private var coinButton: some View {
        Menu {
            if auth.isLoggedIn {
                if model.coinGiven < 2 {
                    ForEach(1...(2 - model.coinGiven), id: \.self) { amount in
                        Button("投 \(amount) 枚硬幣") {
                            Haptics.tap()
                            Task { await model.giveCoins(multiply: amount, repository: repository) }
                        }
                    }
                }
                if model.coinGiven > 0 { Text("已投 \(model.coinGiven) 枚") }
            } else {
                Button("登入後投幣") { router.openLogin() }
            }
        } label: {
            metric("投幣", model.coinGiven > 0 ? "b.circle.fill" : "b.circle",
                   video.coinCount.map { ($0 + model.coinGiven).compactCount },
                   active: model.coinGiven > 0)
        }
        .disabled(model.coinInFlight)
        .accessibilityIdentifier("videoDetail.coin")
    }

    private var favoriteButton: some View {
        Button(action: chooseFolder) {
            metric("收藏", saved ? "star.fill" : "star", video.favoriteCount?.compactCount,
                   active: saved)
        }
        .disabled(saving)
        .accessibilityIdentifier("videoDetail.favorite")
        .confirmationDialog("加入收藏夾", isPresented: $pickingFolder, titleVisibility: .visible) {
            ForEach(folders) { folder in
                Button(folder.title) { save(to: folder) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func toggleLike() {
        guard let mid = auth.activeAccount?.mid else { router.openLogin(); return }
        guard !updatingLike else { return }
        updatingLike = true
        Task {
            defer { updatingLike = false }
            do {
                let previous: Bool
                if let liked { previous = liked }
                else { previous = try await repository.isVideoLiked(video: video) }
                guard mid == auth.activeAccount?.mid else { return }
                try await repository.likeVideo(video: video, action: previous ? 2 : 1)
                guard mid == auth.activeAccount?.mid else { return }
                liked = !previous
                model.detail.likeCount = max(0, video.likeCount + (previous ? -1 : 1))
                Haptics.selection()
            } catch { failure = error.localizedDescription }
        }
    }

    private func chooseFolder() {
        guard let mid = auth.activeAccount?.mid else { router.openLogin(); return }
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let result = try await repository.favoriteFolders(mid: mid)
                guard mid == auth.activeAccount?.mid else { return }
                guard !result.isEmpty else { failure = "目前沒有可用的收藏夾"; return }
                folders = result
                pickingFolder = true
            } catch { failure = error.localizedDescription }
        }
    }

    private func save(to folder: FavoriteFolderSummary) {
        guard !saving, let mid = auth.activeAccount?.mid else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await repository.addToFavorites(video: video, folderID: folder.id)
                guard mid == auth.activeAccount?.mid else { return }
                saved = true
                Haptics.success()
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct LANShareItem: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Wires the 大会员 upgrade sheet plumbing onto the
/// `VideoDetailView` body. Kept in a `ViewModifier` so the
/// body's type-check doesn't compound across the (otherwise)
/// already 350+-line chain — SwiftUI's type-checker has a
/// hard time with modifier chains past ~50 deep, and the
/// `onChange` on the ViewModel's `vipUpgradeReason` plus two
/// separate `vipUpgradeAlert` modifiers would push the body
/// past the threshold.
///
/// Why the modifier takes the *ViewModel* and the local
/// `@State` bindings separately: the menu buttons flip the
/// local `videoUpgradeReason` / `audioUpgradeReason` so the
/// alert can name the specific row the user just tapped,
/// while a *refetched* playurl that hits `-40103` /
/// `-62002` / `-62004` / `-62012` flips the ViewModel's
/// `vipUpgradeReason` — the `onChange` block bridges the
/// two so the same sheet surfaces regardless of which
/// path triggered it.
private struct VipUpgradeSheetModifier: ViewModifier {
    /// The view model owns the *refetch* source. We only
    /// read `vipUpgradeReason` / `preferredQn` /
    /// `preferredAudioQuality` from it; we never write to
    /// anything except `vipUpgradeReason` (clearing it after
    /// the alert presents so a follow-up failure can
    /// re-trigger).
    @ObservedObject var model: VideoDetailViewModel
    /// Menu-driven reason for the video-quality sheet.
    @Binding var videoUpgradeReason: VipUpgradeReason?
    /// Rendered label of the gated row the user tapped
    /// in the *video* quality menu (or the row the
    /// ViewModel was on when a refetch failed).
    @Binding var videoUpgradeLabel: String?
    /// Menu-driven reason for the audio-quality sheet.
    @Binding var audioUpgradeReason: VipUpgradeReason?
    /// Rendered label of the gated row the user tapped
    /// in the *audio* quality menu. Kept on a separate
    /// binding from the video so the two sheets never
    /// stomp each other.
    @Binding var audioUpgradeLabel: String?
    /// Login action (sign-in sheet) — wired from the
    /// modifier caller because the router is `@MainActor`
    /// and the modifier itself is a value type.
    let onLogin: () -> Void
    /// Upgrade action (open B站's account hub) — same
    /// reason as `onLogin`, the modifier doesn't reach
    /// for `UIApplication` itself.
    let onUpgrade: () -> Void

    func body(content: Content) -> some View {
        content
            .vipUpgradeAlert(
                reason: $videoUpgradeReason,
                gatedLabel: videoUpgradeLabel,
                onLogin: onLogin,
                onUpgrade: onUpgrade
            )
            .vipUpgradeAlert(
                reason: $audioUpgradeReason,
                gatedLabel: audioUpgradeLabel,
                onLogin: onLogin,
                onUpgrade: onUpgrade
            )
            .onChange(of: model.vipUpgradeReason) { _, newValue in
                guard let newValue else { return }
                // Render the *current* preferred qn / audio
                // id into the alert body so the sheet names
                // the row the user last tried to switch to.
                // We pick the *video* slot as the label sink
                // because the video quality ladder is the
                // primary VIP-gate; the audio sheet picks up
                // its own label from the menu's own state
                // path.
                if let q = BiliVideoQuality(rawValue: model.preferredQn) {
                    videoUpgradeLabel = q.title(isVIP: false)
                } else if let a = BiliAudioQuality(rawValue: model.preferredAudioQuality) {
                    videoUpgradeLabel = a.title + " · " + L10n.vip.lockedBadge
                }
                videoUpgradeReason = newValue
                // Clear the published reason so the next
                // refetch that hits the same code path can
                // re-trigger the alert (otherwise SwiftUI
                // would skip the onChange when the value
                // didn't change).
                model.vipUpgradeReason = nil
            }
    }
}

struct VideoDetailView: View {
    let video: BiliVideo
    let repository: PaladalaRepository
    /// Optional namespace for the hero / zoom navigation
    /// transition. When the parent `NavigationStack` provides
    /// a `Namespace.ID`, the body is wrapped in
    /// `.navigationTransition(.zoom(sourceID:in:))` and the
    /// system zooms out of the source `VideoCard`'s cover on
    /// push and back into it on pop. `nil` is a no-op — the
    /// standard cross-fade transition is used.
    let heroNamespace: Namespace.ID?
    /// When set, the view is opening an *offline* video
    /// downloaded via `DownloadManager`.  The model uses
    /// `record.dash` to construct a `BiliPlayback` with a
    /// `localContext` pointing at the on-disk bytes, so the
    /// player reads from disk instead of the upstream CDN.
    /// `nil` is the regular network path.
    let localRecord: DownloadRecord?

    @StateObject private var model: VideoDetailViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var miniPlayerStore: MiniPlayerStore
    /// Plugin manager is observed here so the toolbar's
    /// "plugin pinning this video's CDN" indicator flips
    /// in real time when the user toggles a plugin in
    /// 插件中心.  `PluginManager` is a `@MainActor` global
    /// (singleton), so the only "dependency injection" is
    /// the read.
    @ObservedObject private var pluginManager = PluginManager.shared
    @State private var inlineID = UUID()
    @State private var loadRevision = 0
    @AppStorage("paladala.playbackRate") private var playbackRate: Double = 1.0
    @AppStorage("paladala.autoPlayNext") private var autoPlayNext = false
    @State private var presentationSize: CGSize = .zero
    @State private var selectedSection: VideoDetailSection?
    @State private var showsFullDescription = false
    @State private var newCommentText = ""
    @State private var isSubmittingComment = false

    private var videoAspectRatio: CGFloat {
        if presentationSize.width > 0, presentationSize.height > 0 {
            return presentationSize.width / presentationSize.height
        }
        if let track = model.playback?.dash?.video,
           let width = track.width, let height = track.height, width > 0, height > 0 {
            return CGFloat(width) / CGFloat(height)
        }
        return 16.0 / 9
    }

    /// User's preferred comment sort, persisted across launches. The
    /// view writes through to the model and to the underlying fetch
    /// whenever the user toggles the picker.
    @AppStorage("paladala.commentSort") private var storedCommentSort: String = CommentSort.hot.rawValue
    /// User's preferred playback quality, persisted across
    /// launches. Mirrors `model.preferredQn` so a fresh open of
    /// the detail view picks up the user's last pick without a
    /// flash of 1080P → 720P. Default 80 (1080P high) — the
    /// ladder goes higher for VIP users via the same stored
    /// value (qn 116 / 120 / 125 / …).
    @AppStorage("paladala.preferredQn") private var storedPreferredQn: Int = 80
    /// User's preferred audio quality, persisted across
    /// launches. Mirrors `model.preferredAudioQuality`. Default
    /// `BiliAudioQuality.defaultID` (128 kbps AAC, universally
    /// available without VIP).
    @AppStorage("paladala.preferredAudioQuality") private var storedPreferredAudioQuality: Int = BiliAudioQuality.defaultID
    /// Use the scene's material preference for navigation and retry buttons.
    @AppStorage("paladala.materialDesign") private var materialDesign: MaterialDesign = .liquidGlass
    /// User's preferred subtitle visibility. The timed-text track
    /// still loads in the background so enabling subtitles during
    /// playback is instant when the upstream publishes one.
    @AppStorage("paladala.subtitleEnabled") private var storedSubtitleEnabled = true
    @State private var isPreparingLANShare = false
    @State private var lanShareItem: LANShareItem?
    @State private var lanShareError: String?
    /// 大会员 upgrade sheet state for the video-quality menu.
    /// `nil` ⇒ no alert. The menu sets this to the matching
    /// `VipUpgradeReason` (logged-out / not-VIP / expired) when
    /// the user taps a gated row; the alert modifier below
    /// presents the actual sheet. The video / audio paths use
    /// *separate* state so a quality-menu tap does not cancel
    /// an in-flight audio-menu alert and vice versa.
    @State private var videoUpgradeReason: VipUpgradeReason?
    /// Rendered label of the gated video quality the user
    /// tapped (e.g. "4K · 大会员"). Fed into the alert body so
    /// the sheet names the specific row the upgrade unlocks.
    @State private var videoUpgradeLabel: String?
    /// 大会员 upgrade sheet state for the audio-quality menu.
    /// See `videoUpgradeReason` for the design rationale.
    @State private var audioUpgradeReason: VipUpgradeReason?
    /// Rendered label of the gated audio quality the user
    /// tapped (e.g. "320K Hi-Res · 大会员"). Mirrors
    /// `videoUpgradeLabel` for the audio menu.
    @State private var audioUpgradeLabel: String?
    /// YouTube-style next-up overlay state. Shown briefly
    /// when the current item reaches its end (we listen for
    /// `.paladalaVideoDidPlayToEnd`). The overlay either
    /// auto-plays the next related video (when the user has
    /// enabled `paladala.autoPlayNext`) or stays on screen
    /// as a manual countdown the user can dismiss.
    @State private var isShowingNextUp: Bool = false
    @State private var isCountingDownToNext: Bool = false
    @State private var nextUpCountdown: Int = 5
    @State private var nextUpCountdownTask: Task<Void, Never>?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.displayScale) private var displayScale
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// PR-4 (M3): the saved-time-confirmation sheet.  Nil until
    /// the user has progress > 30 s for this bvid.  When set,
    /// a sheet offers "继续观看 MM:SS" or "重新播放".  Auto-dismisses
    /// to nil after the user picks (or taps outside).
    @State private var resumePromptSeconds: Double?
    /// Set once we've shown the resume sheet for this detail
    /// view — without it `.task` re-runs on every re-appear
    /// (e.g. dismissing fullscreen playback) and the sheet
    /// pops again even though the user already chose.
    @State private var didPromptResume = false
    /// Default countdown duration. YouTube uses 5 s; matches
    /// the HIG-recommended transition window for video
    /// chrome.
    private static let nextUpCountdownDuration: Int = 5
    /// Per-playback sleep timer. Late-bound to the actual
    /// `PlayerController` once the inline player mounts via
    /// `miniPlayerStore` — see `.onAppear` / `.onChange(of:)`
    /// below.
    @StateObject private var sleepTimer = SleepTimer(controller: nil)

    init(video: BiliVideo, repository: PaladalaRepository, heroNamespace: Namespace.ID? = nil, localRecord: DownloadRecord? = nil) {
        self.video = video
        self.repository = repository
        self.heroNamespace = heroNamespace
        self.localRecord = localRecord
        _model = StateObject(wrappedValue: VideoDetailViewModel(video: video, localRecord: localRecord))
    }

    /// The active player controller — owned by the `MiniPlayerStore`
    /// now, not by this view. Both the inline `PlayerView` and the
    /// `FullscreenPlayerView` read from the store so the playhead
    /// stays continuous across the inline ↔ fullscreen transition
    /// AND across the mini-player transition.
    private var playerController: PlayerController? {
        miniPlayerStore.controller(for: model.playbackVideo)
    }

    var body: some View {
        GeometryReader { geo in
            let layout = VideoDetailLayout(
                viewport: geo.size, aspectRatio: videoAspectRatio,
                regularWidth: horizontalSizeClass == .regular, displayScale: displayScale
            )
            // Never reparent the AVKit controller when the window changes shape.
            HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                    playerSurface
                        .frame(width: layout.playerWidth, height: layout.playerHeight)
                        .onAppear { sleepTimer.setController(playerController) }
                        .onDisappear { sleepTimer.setController(nil) }
                        .onChange(of: playerController.map(ObjectIdentifier.init)) { _, _ in
                            sleepTimer.setController(playerController)
                        }
                        .overlay {
                            if isShowingNextUp { nextUpOverlay }
                        }
                        .clipped()
                        .padding(.horizontal, layout.playerInset)
                    if layout.showsInfoBelowPlayer {
                        sectionScrollView(.info, belowPlayer: true)
                            .padding(.horizontal, layout.tabletLandscape ? layout.playerInset : 0)
                    } else if layout.panelWidth == 0 {
                        detailPanel(includesInfo: true)
                    }
                }
                .frame(width: layout.columnWidth)
                if layout.panelWidth > 0 {
                    detailPanel(includesInfo: !layout.showsInfoBelowPlayer)
                        .padding(.trailing, layout.tabletLandscape ? layout.playerInset : 0)
                        .frame(width: layout.panelWidth)
                        .background {
                            if !layout.tabletLandscape {
                                Color(uiColor: .secondarySystemBackground)
                                    .overlay(alignment: .leading) { Divider() }
                            }
                        }
                }
            }
            .environment(\.tabletVideoLandscape, layout.tabletLandscape)
            .padding(.top, layout.topInset)
            .toolbar {
                if layout.tabletLandscape {
                    ToolbarItem(placement: .topBarLeading) {
                        toolStrip(.full, inToolbar: true)
                    }
                }
            }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onChange(of: model.subtitleEnabled) { _, value in storedSubtitleEnabled = value }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(verticalSizeClass == .compact ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            // Plugin-status badge in the leading slot. The
            // icon is hidden when no plugin is pinning this
            // video's CDN, so the nav-bar stays clean for
            // the 99% case. When a plugin is active, the
            // puzzle-piece icon makes the override
            // discoverable — the alternative was a silent
            // override that the user could only find via
            // 插件中心, which surfaced as a stream of
            // "why is the manual CDN picker not working?"
            // support tickets. Tapping the badge deep-links
            // to the profile tab (where 插件中心 lives) so
            // the user can toggle the plugin off in one tap.
            ToolbarItem(placement: .topBarLeading) {
                if let pin = activePluginPin() {
                    Button {
                        router.open(.profile)
                    } label: {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.body.weight(.medium))
                            .foregroundStyle(PaladalaTheme.biliPink)
                    }
                    .accessibilityLabel("外掛已固定 CDN 節點 \(pin)，點選前往設定")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    prepareLANShare()
                } label: {
                    if isPreparingLANShare {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "network")
                            .font(.body.weight(.medium))
                    }
                }
                .disabled(model.playback == nil || isPreparingLANShare)
                .accessibilityLabel(L10n.video.shareLANStream)
            }
            ToolbarItem(placement: .topBarTrailing) {
                // ShareLink with the canonical Bilibili URL. The
                // `subject:` populates the Mail subject line and
                // Twitter/X title; the URL itself is what gets
                // handed to the system share sheet. The button
                // is hidden when `bvid` is empty (legacy `aid`-only
                // entries) so we never produce a malformed URL.
                if let shareURL = model.detail.shareURL {
                    ShareLink(
                        item: shareURL,
                        subject: Text(model.detail.title),
                        label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.body.weight(.medium))
                        }
                    )
                    .accessibilityLabel(L10n.common.share)
                }
            }
        }
        .modifier(VideoDetailToolbarGlassModifier(materialDesign: materialDesign))
        .sheet(item: $lanShareItem) { item in
            ActivityShareSheet(items: [
                item.url,
                "\(item.title)\n\(item.url.absoluteString)"
            ])
        }
        .alert(
            L10n.video.shareLANStreamFailed,
            isPresented: Binding(
                get: { lanShareError != nil },
                set: { if !$0 { lanShareError = nil } }
            )
        ) {
            Button(L10n.common.done, role: .cancel) {
                lanShareError = nil
            }
        } message: {
            Text(lanShareError ?? "")
        }
        // 大会员 upgrade sheet plumbing — kept in a
        // `ViewModifier` so the (already 350+-line) body
        // doesn't compound the SwiftUI type-checker cost.
        // The modifier takes both the menu-driven
        // bindings *and* the ViewModel-published reason
        // so a refetch failure surfaces the same sheet
        // the menu raises. See `VipUpgradeSheetModifier`
        // above for the wiring.
        //
        // `onLogin` is passed as a method reference rather
        // than an inline closure because the modifier
        // initializer's parameter position is *not* a
        // `@ViewBuilder` context — the `@EnvironmentObject`
        // dynamic member lookup that lets us write
        // `router.openLogin()` inline at a call
        // site of another modifier does *not* survive
        // across the closure boundary (the compiler sees
        // the closure as a `() -> Void` value with no
        // `router` in scope, and the dynamic member
        // reference fails to resolve). A method reference
        // keeps `router` resolution inside the method's
        // own body where the @EnvironmentObject's wrapped
        // value access works as expected.
        .modifier(
            VipUpgradeSheetModifier(
                model: model,
                videoUpgradeReason: $videoUpgradeReason,
                videoUpgradeLabel: $videoUpgradeLabel,
                audioUpgradeReason: $audioUpgradeReason,
                audioUpgradeLabel: $audioUpgradeLabel,
                onLogin: presentLoginSheet,
                onUpgrade: openVipUpgradePage
            )
        )
        .task(id: loadRevision) {
            // Hydrate the model from the persisted sort before the
            // first fetch — otherwise the in-memory `commentSort`
            // would always be `.hot` on a fresh mount and the user
            // would have to re-toggle the picker.
            let persisted = CommentSort(rawValue: storedCommentSort) ?? .hot
            if model.commentSort != persisted {
                model.commentSort = persisted
            }
            // Same pattern for preferred quality: hydrate from
            // `@AppStorage` so the playurl fetch honours the user's
            // last pick without a visible "load 1080P → refetch as
            // 720P" round-trip.
            if model.preferredQn != storedPreferredQn {
                model.preferredQn = storedPreferredQn
            }
            // Same hydration for the audio-quality preference;
            // independent dimension from video quality so the
            // user can keep "Hi-Res audio" while stepping the
            // video down to 720P for a slow connection.
            if model.preferredAudioQuality != storedPreferredAudioQuality {
                model.preferredAudioQuality = storedPreferredAudioQuality
            }
            if model.subtitleEnabled != storedSubtitleEnabled {
                model.subtitleEnabled = storedSubtitleEnabled
            }
            await model.load(repository: repository, playbackStore: miniPlayerStore)
        }
        .modifier(ResumePromptSheetModifier(
            seconds: $resumePromptSeconds,
            bvid: model.detail.bvid,
            continueAction: {
                Haptics.tap()
                playerController?.seek(to: resumePromptSeconds ?? 0)
                playerController?.play()
                resumePromptSeconds = nil
            },
            restartAction: {
                Haptics.tap()
                PlayProgressStore.shared.clear(bvid: model.detail.bvid)
                playerController?.seek(to: 0)
                playerController?.play()
                resumePromptSeconds = nil
            }
        ))
        // The initial callback handles local playback and reattaches
        // retained sessions after returning from a child route.
        .onChange(of: model.playback, initial: true) { _, playback in
            guard let playback else { return }
            // Read saved progress before the new AVPlayer's first tick
            // writes zero. An attached session already owns its playhead.
            if !didPromptResume {
                didPromptResume = true
                let duration = playback.dash?.video.totalDuration ?? Double(model.playbackVideo.duration)
                let saved = PlayProgressStore.shared.lastProgress(for: model.detail.bvid)?.currentTime
                let seconds = saved ?? playback.resumeTime
                if playerController == nil, seconds > 30, seconds < duration - 30 {
                    resumePromptSeconds = seconds
                }
            }
            miniPlayerStore.bind(
                video: model.playbackVideo, playback: playback, repository: repository,
                owner: inlineID, preferredRate: Float(playbackRate)
            )
        }
        .onDisappear {
            // AVKit owns fullscreen and temporarily hides this view.
            // The inline session stays attached through that transition.
            guard playerController?.isNativeFullscreenActive != true else { return }
            miniPlayerStore.detachInline(owner: inlineID)
        }
        // Hero / zoom transition — only attached when a
        // namespace is available. The system looks up the
        // source view by `video.id` (the same string the
        // `VideoCard` used for `matchedTransitionSource`) and
        // animates a zoom between the card's cover image and
        // this view's body. Without a namespace the
        // transition falls back to the standard
        // cross-fade.
        .modifier(HeroDestinationModifier(videoID: video.id, namespace: heroNamespace))
        // YouTube-style "next up" + auto-play. Listens for
        // the `.paladalaVideoDidPlayToEnd` notification that
        // `AVPlayerController` posts when the current item
        // reaches its end. Branches on the user's auto-play
        // preference:
        //   - `autoPlayNext` on  → countdown overlay
        //     (5 s) then auto-advance via `advanceToNextUp()`.
        //   - `autoPlayNext` off → still surface the overlay
        //     but no countdown; the user has to tap "立即播放"
        //     or "取消" to dismiss.
        .onReceive(NotificationCenter.default.publisher(for: .paladalaVideoDidPlayToEnd)) { notification in
            guard let item = notification.object as? AVPlayerItem,
                  let controller = playerController,
                  controller.player.currentItem === item,
                  controller.playbackState == .ready else { return }
            handleVideoDidEnd()
        }
    }

    private func detailPanel(includesInfo: Bool) -> some View {
        // Only choose a fallback for an untouched sidebar. A deliberate
        // selection, including an empty queue the user wants to retry, wins.
        let showDiscussion = !model.isLoading && !model.relatedVideosLoading &&
            model.relatedVideos.isEmpty && !model.comments.isEmpty
        let current = VideoDetailSection.visible(
            selection: selectedSection, includesInfo: includesInfo, preferComments: showDiscussion
        )
        return VStack(spacing: 0) {
            DetailSectionBar(includesInfo: includesInfo, selection: current,
                             commentCount: model.displayedCommentCount,
                             hasRecommendations: !model.relatedVideos.isEmpty,
                             autoPlayNext: $autoPlayNext) {
                selectedSection = $0
            }
            sectionScrollView(current)
        }
    }

    // The combined section and toolbar types exhausted the iPad main stack
    // when SwiftUI resolved them during the first navigation transition.
    private func sectionScrollView(_ section: VideoDetailSection, belowPlayer: Bool = false) -> some View {
        DetailSectionScrollView(section: section, belowPlayer: belowPlayer) {
            switch section {
            case .info:
                VideoInfoSection(
                    model: model, repository: repository, playerController: playerController,
                    belowPlayer: belowPlayer, materialDesign: materialDesign,
                    showsFullDescription: $showsFullDescription,
                    retry: { loadRevision += 1 }, selectComments: { selectedSection = .comments },
                    toolStrip: { toolStrip($0) }
                )
            case .comments:
                VideoCommentsSection(
                    model: model, repository: repository, materialDesign: materialDesign,
                    storedCommentSort: $storedCommentSort, newCommentText: $newCommentText,
                    isSubmittingComment: $isSubmittingComment,
                    selectComments: { selectedSection = .comments }
                )
            case .recommendations:
                VideoRecommendationsSection(model: model, repository: repository, autoPlayNext: $autoPlayNext)
            }
        } loadMore: {
            Task { await model.loadMoreComments(repository: repository) }
        }
    }

    private func toolStrip(_ layout: VideoToolStrip.Layout, inToolbar: Bool = false) -> VideoToolStrip {
        VideoToolStrip(
            layout: layout, inToolbar: inToolbar, model: model, repository: repository, playerController: playerController,
            sleepTimer: sleepTimer, playbackRate: $playbackRate,
            storedPreferredQn: $storedPreferredQn, storedPreferredAudioQuality: $storedPreferredAudioQuality,
            videoUpgradeReason: $videoUpgradeReason, videoUpgradeLabel: $videoUpgradeLabel,
            audioUpgradeReason: $audioUpgradeReason, audioUpgradeLabel: $audioUpgradeLabel
        )
    }

    /// First enabled plugin whose `cdn.pinHost` is non-empty,
    /// or `nil` when no plugin is overriding the CDN for this
    /// video. Computed on every render so the toolbar's
    /// leading puzzle-piece badge flips in real time when the
    /// user toggles a plugin in 插件中心. Returns the
    /// `pinHost` string (used as the badge's accessibility
    /// label) rather than a bool so the toolbar item can
    /// include the host in its hint.
    private func activePluginPin() -> String? {
        for plugin in pluginManager.plugins where plugin.enabled {
            if let host = plugin.rules?.cdn?.pinHost, !host.isEmpty {
                return host
            }
        }
        return nil
    }

    private func prepareLANShare() {
        guard let playback = model.playback else { return }
        isPreparingLANShare = true
        lanShareError = nil
        Task { @MainActor in
            do {
                let url = try await LocalHLSProxyServer.shared
                    .lanShareURL(for: playback)
                lanShareItem = LANShareItem(
                    url: url,
                    title: model.detail.title
                )
                diagLog(.proxy, "LAN stream share URL issued",
                        details: [
                            "bvid": model.detail.bvid,
                            "url": url.absoluteString
                        ])
            } catch {
                lanShareError = error.localizedDescription
            }
            isPreparingLANShare = false
        }
    }

    @ViewBuilder
    private var playerSurface: some View {
        ZStack(alignment: .topLeading) {
            if let playback = model.playback, let controller = playerController {
                PlayerView(
                    playback: playback,
                    video: model.detail,
                    repository: repository,
                    subtitleTrack: model.subtitleEnabled ? model.subtitleTrack : nil,
                    danmakuItems: model.danmakuEnabled ? model.danmakuItems : [],
                    controller: controller,
                    sleepTimer: sleepTimer
                )
                    .onReceive(controller.$presentationSize) { size in
                        if presentationSize != size { presentationSize = size }
                    }
                    .onAppear { model.isPlaying = true }
                    .onDisappear { model.isPlaying = false }

            } else {
                CoverImage(url: model.detail.coverURL)
                    .overlay {
                        LinearGradient(
                            colors: [.black.opacity(0.15), .black.opacity(0.62)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .overlay {
                        if model.errorMessage != nil {
                            Button { loadRevision += 1 } label: {
                                Label("重試播放", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.borderedProminent)
                        } else if model.isLoading {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 58))
                                .foregroundStyle(.white)
                        }
                    }
            }
            // The inline surface no longer draws custom fullscreen chrome;
            // AVKit's native controls already provide that button. Timed
            // text now lives inside PlayerView so it follows inline and
            // fullscreen playback surfaces consistently.
        }
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: .continuous))
    }

    /// Method-reference callback for the 大会员 upgrade
    /// sheet's "去登录" action. Lives on the view (not as
    /// an inline closure) because the modifier's parameter
    /// context can't resolve `@EnvironmentObject`'s dynamic
    /// member lookup; a method reference keeps the
    /// `router.openLogin()` call inside this method body
    /// where the wrapped value access works.
    private func presentLoginSheet() {
        router.openLogin()
    }

    /// Method-reference callback for the 大会员 upgrade
    /// sheet's "去开通/续费" action. Routes through
    /// `UIApplication.open` because B站's account hub lives
    /// off-app; an in-app WebView wrapper would be a
    /// follow-up (see CHANGELOG "Unreleased — premium
    /// quality" risk note).
    private func openVipUpgradePage() {
        UIApplication.shared.open(VipUpgradeURL.upgrade)
    }

    /// YouTube-style "next up" overlay shown briefly when the
    /// current video reaches its end and the user has the
    /// auto-play queue populated. Shows the next-up cover +
    /// title with a 5-second countdown; tapping the overlay
    /// jumps to it immediately. Auto-dismisses when the
    /// countdown hits zero — the parent view then either
    /// navigates to the next-up (when `autoPlayNext` is on)
    /// or hides the overlay.
    @ViewBuilder
    private var nextUpOverlay: some View {
        if isShowingNextUp {
            // PR-6 (M4): the overlay is now always rendered when
            // the video ends.  When the related-queue is empty
            // (`nextUpIndex == nil` or out of range) we still
            // surface a "replay / back to feed" card so the user
            // has somewhere to go from the end-of-video state
            // instead of being stuck on the last frame.
            let hasQueue: Bool = {
                guard let next = model.nextUpIndex else { return false }
                return next < model.relatedVideos.count
            }()
            VStack(spacing: 12) {
                if hasQueue, let next = model.nextUpIndex,
                   next < model.relatedVideos.count {
                    let video = model.relatedVideos[next]
                    Text("下一個影片")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    CoverImage(url: video.coverURL)
                        .frame(width: 200, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: PaladalaTheme.cornerStyle))
                    Text(video.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                } else {
                    Text("已經看完了")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                HStack(spacing: 12) {
                    if hasQueue {
                        Button {
                            Haptics.tap()
                            advanceToNextUp()
                        } label: {
                            Label("立即播放", systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.white)
                        .foregroundStyle(.black)
                    } else {
                        // PR-6 (M4) end-of-video replay path.  The
                        // original code rendered the overlay only
                        // when there was a queue; empty-queue
                        // videos (very common — most older clips
                        // have no related list) left the user
                        // stranded.  Always offer replay + back.
                        Button {
                            Haptics.tap()
                            playerController?.play()
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isShowingNextUp = false
                            }
                        } label: {
                            Label("重新播放", systemImage: "arrow.counterclockwise")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.white)
                        .foregroundStyle(.black)
                        Button {
                            Haptics.tap()
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isShowingNextUp = false
                            }
                            router.open(.home)
                        } label: {
                            Label("回到首頁", systemImage: "house.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(.white)
                    }
                }
                if isCountingDownToNext && hasQueue {
                    Text("\(nextUpCountdown) 秒後自動播放")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .transition(.opacity)
                }
            }
            .padding(20)
            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: PaladalaTheme.cornerStyle))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity.combined(with: .scale(scale: 0.92)))
        }
    }

    /// Helper invoked from both the "立即播放" button and the
    /// countdown-timer expiry. Pops the next-up entry off the
    /// queue, navigates to it, and resets the cursor.
    private func advanceToNextUp() {
        guard let video = model.consumeNextUp() else { return }
        nextUpCountdownTask?.cancel()
        withAnimation(.easeInOut(duration: 0.22)) {
            isShowingNextUp = false
            isCountingDownToNext = false
        }
        router.openVideo(video)
    }

    /// End-of-stream handler. Subscribed to
    /// `.paladalaVideoDidPlayToEnd`. Branches on the user's
    /// `paladala.autoPlayNext` preference:
    ///   - off: surface the overlay with no countdown; user
    ///     must tap "立即播放" or "取消".
    ///   - on: start a 5 s countdown that auto-advances.
    ///
    /// Skipped entirely when the recommendation queue is
    /// empty (Bilibili returned no related videos) so the
    /// user doesn't see an overlay with no actionable
    /// content.
    private func handleVideoDidEnd() {
        nextUpCountdownTask?.cancel()
        nextUpCountdown = Self.nextUpCountdownDuration
        // PR-6 (M4): always render the end-overlay, even when the
        // related-queue is empty.  Previously the early-return
        // left the player frozen on the last frame with no CTA.
        // The conditional inside the overlay (`hasQueue`) flips the
        // body between "Replay + Back-to-feed" and the normal
        // "立即播放 next" countdown.
        let hasQueue = (model.nextUpIndex != nil)
            && (model.nextUpIndex ?? 0) < model.relatedVideos.count
        if !hasQueue {
            // No queue → show the static "replay + return" card.
            isCountingDownToNext = false
            withAnimation(.easeInOut(duration: 0.22)) {
                isShowingNextUp = true
            }
            return
        }
        withAnimation(.easeInOut(duration: 0.22)) {
            isShowingNextUp = true
            isCountingDownToNext = autoPlayNext
        }
        guard isCountingDownToNext else { return }
        nextUpCountdownTask = Task { @MainActor in
            while nextUpCountdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                nextUpCountdown -= 1
            }
            advanceToNextUp()
        }
    }
}

/// Defer the selected content until SwiftUI evaluates this scroll view,
/// after the enclosing GeometryReader and column stacks have returned.
private struct DetailSectionScrollView<Content: View>: View {
    let section: VideoDetailSection
    let belowPlayer: Bool
    @ViewBuilder let content: () -> Content
    let loadMore: () -> Void
    @Environment(\.tabletVideoLandscape) private var tabletLandscape

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m, content: content)
                .padding(.horizontal, tabletLandscape ? 0 : (belowPlayer ? PaladalaTheme.Spacing.xxl : PaladalaTheme.Spacing.l))
                .padding(.top, belowPlayer ? PaladalaTheme.Spacing.xl : PaladalaTheme.Spacing.m)
                .padding(.bottom, PaladalaTheme.Spacing.xxl)
                .frame(maxWidth: belowPlayer ? .infinity : 720)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            section == .comments && geometry.contentOffset.y > 1 &&
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 200
        } action: { _, nearEnd in
            if nearEnd { loadMore() }
        }
        .id(section)
    }
}

private struct VideoCreator: View {
    let video: BiliVideo
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if video.ownerMid > 0 {
            NavigationLink(value: UPProfileRoute.up(mid: video.ownerMid)) { identity }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .accessibilityHint("開啟 UP 主個人主頁")
        } else {
            identity
        }
    }

    private var identity: some View {
        HStack(spacing: 10) {
            ResilientImage(url: video.ownerFaceURL, maximumPixelSize: 144,
                           placeholderInitial: String(video.ownerName.prefix(1)))
                .frame(width: 38, height: 38)
                .clipShape(Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(video.ownerName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    if video.ownerMid > 0 {
                        Image(systemName: "chevron.forward")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                if let date = video.publishDate {
                    Text(date.relativeDateLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct VideoDescription: View {
    let text: String
    @Binding var expanded: Bool
    @State private var previewHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let description = Text(text)
            .font(.subheadline)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)

        VStack(alignment: .leading, spacing: 0) {
            description
                .lineLimit(expanded ? nil : 2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if !expanded { previewHeight = height }
                }
                .background {
                    if !expanded {
                        description.hidden()
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                    }
                }

            if expanded || fullHeight > previewHeight + 1 {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(expanded ? "收起" : "顯示更多")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(expanded ? "收起影片說明" : "展開影片說明")
            }
        }
    }
}

private struct VideoInfoSection: View {
    @ObservedObject var model: VideoDetailViewModel
    let repository: PaladalaRepository
    let playerController: PlayerController?
    let belowPlayer: Bool
    let materialDesign: MaterialDesign
    @Binding var showsFullDescription: Bool
    @Environment(\.tabletVideoLandscape) private var tabletLandscape
    let retry: () -> Void
    let selectComments: () -> Void
    let toolStrip: (VideoToolStrip.Layout) -> VideoToolStrip
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        header
        if let error = model.errorMessage {
            VStack(alignment: .leading, spacing: 8) {
                ErrorBanner(message: error)
                if model.playback == nil {
                    Button(action: retry) {
                        Label("重試播放", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(PaladalaGlassButtonStyle(materialDesign: materialDesign))
                }
            }
        }
        let description = model.detail.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty {
            VideoDescription(text: description, expanded: $showsFullDescription)
        }
        if model.aiSummary != nil || model.aiSummaryLoading {
            aiSummarySection
        }
        if !belowPlayer {
            if let index = model.nextUpIndex, model.relatedVideos.indices.contains(index) {
                let next = model.relatedVideos[index]
                NavigationLink(value: next) {
                    RelatedVideoCard(video: next, isNextUp: true)
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
            } else if model.relatedVideos.isEmpty, !model.relatedVideosLoading,
                      model.aiSummary == nil, !model.aiSummaryLoading,
                      let comment = model.comments.first {
                VideoCommentPreview(comment: comment, sort: model.commentSort, open: selectComments)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
            VStack(alignment: .leading, spacing: 7) {
                Text(model.detail.title)
                    .font(belowPlayer ? .title2.bold() : .title3.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("videoDetail.title")
                VideoMetadata(video: model.detail)
            }
            if tabletLandscape {
                let layout = typeSize >= .xxLarge
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    VideoCreator(video: model.detail)
                        .frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
                    actions
                        .layoutPriority(1)
                }
            } else {
                creatorAndTools
                actions
            }
            Divider()
        }
    }

    private var actions: some View {
        VideoActionsBar(model: model, repository: repository)
            .id(model.detail.id)
    }

    private var creatorAndTools: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: PaladalaTheme.Spacing.s))
            : AnyLayout(HStackLayout(spacing: PaladalaTheme.Spacing.s))
        return layout {
            VideoCreator(video: model.detail)
                .frame(minWidth: 118, maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .horizontal) {
                toolStrip(.full)
                toolStrip(.standard)
                toolStrip(.quick)
                toolStrip(.menu)
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
        }
    }

    /// Bilibili official "AI 视频总结" card. Header row is
    /// always visible (while data exists or is loading); the
    /// prose + chapter outline render only when expanded.
    /// Tapping a chapter seeks the player to that timestamp
    /// via `VideoDetailViewModel.seekAIOutline(...)`.
    private var aiSummarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    model.aiSummaryExpanded.toggle()
                }
                Haptics.selection()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(PaladalaTheme.biliPink)
                    Text(L10n.aiSummary.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Spacer()
                    if model.aiSummaryLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else if let summary = model.aiSummary {
                        if !summary.outline.isEmpty {
                            Text("\(summary.outline.count) 個章節")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: model.aiSummaryExpanded
                              ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(model.aiSummaryExpanded ? "收起摘要" : "展開摘要")

            if model.aiSummaryExpanded, let summary = model.aiSummary {
                aiSummaryExpandedBody(summary)
            }
        }
        .padding(.horizontal, tabletLandscape ? 0 : PaladalaTheme.Spacing.m)
        .padding(.vertical, tabletLandscape ? 0 : PaladalaTheme.Spacing.s)
        .background(Color.accentColor.opacity(tabletLandscape ? 0 : 0.065), in: .rect(cornerRadius: 14))
    }

    /// Body of the AI summary card (rendered only when expanded).
    /// Renders the Markdown prose via `Text(.init(...))` so
    /// `**bold**`, `_italic_`, and `[link](url)` survive without
    /// pulling in a Markdown parser; the outline is a chapter
    /// header row plus a list of bullet rows under it, each of
    /// which seeks the player to its own timestamp.
    @ViewBuilder
    private func aiSummaryExpandedBody(_ summary: BiliAISummary) -> some View {
        if !summary.summary.isEmpty {
            Text(.init(summary.summary))
                .font(PaladalaTheme.FontRole.bodySmall)
                .foregroundStyle(PaladalaTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        if !summary.outline.isEmpty {
            Divider().padding(.vertical, 4)
            Text(L10n.aiSummary.chapters)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(summary.outline) { chapter in
                    chapterHeader(chapter)
                    if !chapter.partOutline.isEmpty {
                        ForEach(chapter.partOutline) { bullet in
                            bulletRow(bullet)
                        }
                    }
                    if chapter.id != summary.outline.last?.id {
                        Divider().padding(.vertical, 6)
                    }
                }
            }
        }
    }

    /// Chapter header row in the AI outline. Tapping it seeks
    /// to the chapter's start timestamp and provides the chapter
    /// title + bullet count.
    @ViewBuilder
    private func chapterHeader(_ chapter: BiliAISummaryChapter) -> some View {
        Button {
            model.seekAIOutline(
                toSeconds: Double(chapter.timestamp),
                controller: playerController
            )
            Haptics.tap()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(chapter.timestampLabel)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(PaladalaTheme.biliPink)
                    .frame(width: 52, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                    if !chapter.partOutline.isEmpty {
                        Text("\(chapter.partOutline.count) 個要點")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "play.circle")
                    .font(.callout)
                    .foregroundStyle(PaladalaTheme.biliPink.opacity(0.85))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(chapter.timestampLabel) \(chapter.title)")
        .accessibilityHint(L10n.aiSummary.seekHint)
    }

    /// One bullet row nested inside a chapter. The wire shape
    /// (`outline[].part_outline[]`) gives every bullet its own
    /// timestamp the player can seek to, so bullets are their
    /// own tap targets rather than passive text.
    @ViewBuilder
    private func bulletRow(_ bullet: BiliAISummaryBullet) -> some View {
        Button {
            model.seekAIOutline(
                toSeconds: Double(bullet.timestamp),
                controller: playerController
            )
            Haptics.tap()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(bullet.timestampLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PaladalaTheme.biliPink.opacity(0.85))
                    .frame(width: 52, alignment: .leading)
                Text(bullet.content)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.leading, 14)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(bullet.timestampLabel) \(bullet.content)")
        .accessibilityHint(L10n.aiSummary.seekHint)
    }
}

/// Keep the menu hierarchy out of the title block while ViewThatFits
/// tries progressively smaller sets of shortcuts.
private struct VideoToolStrip: View {
    enum Layout { case full, standard, quick, menu }

    let layout: Layout
    let inToolbar: Bool
    @ObservedObject var model: VideoDetailViewModel
    let repository: PaladalaRepository
    let playerController: PlayerController?
    @ObservedObject var sleepTimer: SleepTimer
    @Binding var playbackRate: Double
    @Binding var storedPreferredQn: Int
    @Binding var storedPreferredAudioQuality: Int
    @Binding var videoUpgradeReason: VipUpgradeReason?
    @Binding var videoUpgradeLabel: String?
    @Binding var audioUpgradeReason: VipUpgradeReason?
    @Binding var audioUpgradeLabel: String?
    @EnvironmentObject private var authStore: AuthStore

    var body: some View {
        HStack(spacing: 0) {
            if showsSubtitles { subtitleToggle }
            if layout != .menu { danmakuToggle }
            if showsQuality {
                Divider().frame(height: 18).padding(.horizontal, 6)
                qualityMenu
            }
            if layout != .menu { speedMenu }
            if layout == .full { downloadButton }
            Menu {
                if !showsSubtitles, model.subtitleTrack != nil {
                    Toggle(isOn: $model.subtitleEnabled) {
                        Label("字幕", systemImage: "captions.bubble")
                    }
                }
                if layout == .menu {
                    Toggle(isOn: $model.danmakuEnabled) {
                        Label("彈幕", systemImage: "text.bubble")
                    }
                }
                if !showsQuality { qualityMenu }
                if layout == .menu { speedMenu }
                audioQualityMenu
                sleepTimerMenu
                if layout != .full { downloadButton }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("播放設定")
            .accessibilityIdentifier("videoDetail.playbackSettings")
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, layout == .menu ? 0 : 4)
        .fixedSize()
        .background(.quaternary.opacity(inToolbar ? 0 : 0.4), in: Capsule())
    }

    // On a phone, prioritise an available caption track in the space
    // normally used by the quality menu. Both remain reachable in More.
    private var showsSubtitles: Bool {
        model.subtitleTrack != nil && (layout == .full || layout == .standard)
    }

    private var showsQuality: Bool {
        layout == .full || (layout == .standard && !showsSubtitles)
    }

    /// Playback-rate menu — 0.5x through 5x. Persisted via
    /// `paladala.playbackRate` so the choice survives across
    /// videos and launches; re-applied whenever a new
    /// controller/session spins up (the AVKit transport's own
    /// speed picker caps out at 2x, which is why this menu
    /// exists despite the system surface).
    private var speedMenu: some View {
        let selected = playerController.map { Double($0.playbackRate) } ?? playbackRate
        return Menu {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0, 5.0], id: \.self) { rate in
                Button {
                    Haptics.selection()
                    playbackRate = rate
                    playerController?.setRate(Float(rate))
                } label: {
                    if selected == rate {
                        Label(rateLabel(rate), systemImage: "checkmark")
                    } else {
                        Text(rateLabel(rate))
                    }
                }
                .disabled(rate > 2 && playerController?.fastForwardUnavailable == true)
            }
        } label: {
            Text(rateLabel(selected))
                .monospacedDigit()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("播放速度")
        .accessibilityValue(rateLabel(selected))
    }

    private func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private var subtitleToggle: some View {
        playbackToggle("字幕", symbol: "captions.bubble", isOn: $model.subtitleEnabled)
    }

    private var danmakuToggle: some View {
        playbackToggle("彈幕", symbol: "text.bubble", isOn: $model.danmakuEnabled)
    }

    private func playbackToggle(_ title: LocalizedStringKey, symbol: String, isOn: Binding<Bool>) -> some View {
        Button {
            Haptics.selection()
            isOn.wrappedValue.toggle()
        } label: {
            Image(systemName: isOn.wrappedValue ? symbol + ".fill" : symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : .primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(isOn.wrappedValue ? "開啟" : "關閉")
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private var downloadButton: some View {
        let completed: Bool
        if case .downloaded = model.downloadState { completed = true } else { completed = false }
        return Button {
            Haptics.tap()
            model.onDownloadTap()
        } label: {
            Group {
                switch model.downloadState {
                case .notDownloaded:
                    Label("下載", systemImage: "arrow.down.circle")
                case .downloading(let progress):
                    Text(progress.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                        .accessibilityLabel("取消下載，已下載 \(Int(progress * 100))%")
                case .downloaded:
                    Label("已下載", systemImage: "checkmark.circle.fill")
                case .failed:
                    Label("重試下載", systemImage: "arrow.clockwise.circle")
                }
            }
            .labelStyle(.iconOnly)
            .font(.body.weight(.medium))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(model.playback == nil || completed)
    }

    private var sleepTimerMenu: some View {
        Menu {
            Button(L10n.video.sleepTimer.off) { sleepTimer.cancel() }
            Button(L10n.video.sleepTimer.minutes15) { sleepTimer.start(minutes: 15) }
            Button(L10n.video.sleepTimer.minutes30) { sleepTimer.start(minutes: 30) }
            Button(L10n.video.sleepTimer.minutes60) { sleepTimer.start(minutes: 60) }
        } label: {
            Label(L10n.video.sleepTimer.title, systemImage: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz")
        }
        .disabled(playerController == nil)
    }

    /// Quality menu lifted out of `controlPanel` so the helper that
    /// maps qn code → label stays scoped to this file. The menu
    /// itself is a standard SwiftUI `Menu` — no custom chrome — so
    /// it inherits the same Liquid Glass background the rest of the
    /// toolbar uses.
    ///
    /// VIP-gated qualities are dimmed but still tappable. A
    /// tap on a gated row sets `videoUpgradeReason` (and the
    /// matching rendered label) so the alert modifier at the
    /// root of the view presents the upgrade sheet — the row
    /// is **not** marked `.disabled`, on purpose: a non-VIP
    /// user should see the upgrade path the moment they
    /// express interest in a 4K row, not have to dig into a
    /// hidden sub-menu. Tapping a non-gated row falls through
    /// to the regular `setPreferredQn` refetch.
    private var qualityMenu: some View {
        let isVIP = authStore.activeAccount?.vipBadge?.canAccessGatedQuality == true
        let activeBadge = authStore.activeAccount?.vipBadge
        // `BiliPlayback.acceptQuality` is the per-video
        // server-published ladder of qn values B站 is
        // actually willing to serve for this video + this
        // account.  When the field is present, the menu
        // filters `BiliVideoQuality.allCases` down to the
        // qns B站 returned; when it is `nil` (legacy PGC,
        // missing-field drift, or a playback that ran
        // through the durl fallback) the menu falls back
        // to the full ladder so an old / non-DASH response
        // still gets the previous behaviour.  Membership
        // gating is a *separate* concern from server-side
        // availability and is layered on top of the
        // accept-quality filter below.
        let availableQns: Set<Int>? = model.playback?.acceptQuality.map { Set($0) }
        let allLadder = BiliVideoQuality.allCases
        let visibleLadder: [BiliVideoQuality] = {
            if let availableQns {
                let filtered = allLadder.filter { availableQns.contains($0.rawValue) }
                return filtered.isEmpty ? allLadder : filtered
            }
            return allLadder
        }()
        return Menu {
            ForEach(visibleLadder.reversed()) { quality in
                // `let qn` is hoisted out of the `Button`
                // closure and into the `ForEach` closure so
                // both the action and the label closures can
                // read it. `Button { ... } label: { ... }`
                // uses two sibling closures — Swift's
                // definite-init check refuses a `let qn`
                // declared inside the action closure that is
                // then referenced by the label closure, and
                // the type-checker has gotten stricter about
                // it under Swift 6.
                let qn = quality.rawValue
                Button {
                    // Same-row tap: no-op. The check sits
                    // *before* the VIP gate so a user re-tapping
                    // their current (non-gated) row does not
                    // refetch the playurl.
                    guard model.preferredQn != qn else { return }
                    // VIP-gated path: drop the refetch and
                    // raise the upgrade sheet. The reason
                    // resolution follows the auth state — a
                    // signed-out user gets `.loggedOut` (so the
                    // sheet exposes the "去登录" branch), a
                    // signed-in non-VIP user gets `.notVIP`,
                    // and a user whose membership lapsed gets
                    // `.expired`.
                    if quality.requiresVIP && !isVIP {
                        videoUpgradeLabel = quality.title(isVIP: false)
                        videoUpgradeReason = Self.resolveUpgradeReason(
                            isLoggedIn: authStore.isLoggedIn,
                            badge: activeBadge
                        )
                        return
                    }
                    storedPreferredQn = qn
                    Task { await model.setPreferredQn(qn, repository: repository) }
                } label: {
                    let title = quality.title(isVIP: isVIP)
                    if (model.playback?.selectedVideoQn ?? model.preferredQn) == qn {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            Text(currentQualityLabel())
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.player.quality)
        .accessibilityValue(currentQualityLabel())
    }

    /// Resolve the upgrade-sheet reason from the current auth
    /// state. Centralised so the video menu and the audio menu
    /// make the *exact* same decision — a code path drift
    /// between the two would let one menu show "去登录" while
    /// the other shows "续费" for the same user, which is a
    /// paper-cut we'd otherwise find from a bug report.
    private static func resolveUpgradeReason(
        isLoggedIn: Bool,
        badge: BiliVIPBadge?
    ) -> VipUpgradeReason {
        if !isLoggedIn { return .loggedOut }
        // Signed in: classify by badge state. An expired
        // badge is *not* the same as a missing one — the
        // sheet copy and primary action differ.
        if let badge, badge.kind != .none, badge.isExpired { return .expired }
        return .notVIP
    }

    /// Audio quality menu, sibling of `qualityMenu`. The user
    /// picks one of four ladder entries; gated entries route
    /// to the upgrade sheet (the same `VipUpgradeReason` /
    /// `.vipUpgradeAlert` path the video menu uses — the
    /// audio / video states are separate so a video-menu
    /// alert and an audio-menu alert never collide).
    /// Default state honours `model.preferredAudioQuality`.
    private var audioQualityMenu: some View {
        let isVIP = authStore.activeAccount?.vipBadge?.canAccessGatedQuality == true
        let activeBadge = authStore.activeAccount?.vipBadge
        // Sibling of the `qualityMenu` filter: the audio
        // menu only renders ids the upstream actually
        // returned.  `BiliPlayback.acceptAudioQuality` is
        // the per-video server-published ladder; `nil` for
        // legacy / non-DASH responses falls back to the
        // full 4-step ladder so the menu still renders.
        let availableAudioQns: Set<Int>? = model.playback?.acceptAudioQuality.map { Set($0) }
        let allAudioLadder = BiliAudioQuality.allCases
        let visibleAudioLadder: [BiliAudioQuality] = {
            if let availableAudioQns {
                let filtered = allAudioLadder.filter { availableAudioQns.contains($0.rawValue) }
                return filtered.isEmpty ? allAudioLadder : filtered
            }
            return allAudioLadder
        }()
        return Menu {
            ForEach(visibleAudioLadder) { audio in
                // Hoisted for the same Swift 6 definite-init
                // reason as `qualityMenu` — sibling closures
                // can no longer share a `let` declared in
                // only one of them.
                let qn = audio.rawValue
                Button {
                    // Same-row tap: no-op (sits *before* the
                    // VIP gate, see the matching comment in
                    // `qualityMenu` for the rationale).
                    guard model.preferredAudioQuality != qn else { return }
                    if audio.requiresVIP && !isVIP {
                        audioUpgradeLabel = audio.title + " · " + L10n.vip.lockedBadge
                        audioUpgradeReason = Self.resolveUpgradeReason(
                            isLoggedIn: authStore.isLoggedIn,
                            badge: activeBadge
                        )
                        return
                    }
                    storedPreferredAudioQuality = qn
                    Task {
                        await model.setPreferredAudioQuality(
                            qn,
                            repository: repository
                        )
                    }
                } label: {
                    let title = audio.title +
                        (audio.requiresVIP && !isVIP ? " · " + L10n.vip.lockedBadge : "")
                    if (model.playback?.selectedAudioQn ?? model.preferredAudioQuality) == qn {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            Label("\(L10n.player.audioQuality) · \(currentAudioQualityLabel())", systemImage: "speaker.wave.2")
        }
    }

    /// Map the current preferred qn to the user-facing label.
    /// Used by both the quality menu's label and the toolbar
    /// preview. Falls back to "<qn>P" for ladder entries we
    /// don't model so the toolbar never renders empty.
    private func qnLabel(_ qn: Int) -> String {
        if let q = BiliVideoQuality(rawValue: qn) {
            let isVIP = authStore.activeAccount?.vipBadge?.canAccessGatedQuality == true
            return q.title(isVIP: isVIP)
        }
        return "\(qn)P"
    }

    /// Render the current quality label for the toolbar button.
    /// Honours the active user's VIP status so a VIP-only entry
    /// shows the proper "1080P Hi-Res · 大会员" label rather
    /// than the bare ladder name.
    private func currentQualityLabel() -> String {
        qnLabel(model.playback?.selectedVideoQn ?? model.preferredQn)
    }

    /// Render the current audio-quality label for the toolbar
    /// button. Honors VIP gating.
    private func currentAudioQualityLabel() -> String {
        if let q = BiliAudioQuality(rawValue: model.playback?.selectedAudioQn ?? model.preferredAudioQuality) {
            let isVIP = authStore.activeAccount?.vipBadge?.canAccessGatedQuality == true
            return q.title + (q.requiresVIP && !isVIP ? " · " + L10n.vip.lockedBadge : "")
        }
        return "\(model.preferredAudioQuality)K"
    }
}

private struct VideoCommentPreview: View {
    let comment: BiliComment
    let sort: CommentSort
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                HStack {
                    Text(sort == .hot ? "熱門評論" : "最新評論")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text("\(Text(comment.authorName).bold())　\(comment.message)")
                    .font(.subheadline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.secondary)
            }
            .padding(PaladalaTheme.Spacing.m)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 14))
        }
        .buttonStyle(PaladalaPressBounceButtonStyle())
        .accessibilityHint("查看評論")
    }
}

private struct VideoCommentsSection: View {
    @ObservedObject var model: VideoDetailViewModel
    let repository: PaladalaRepository
    let materialDesign: MaterialDesign
    @Binding var storedCommentSort: String
    @Binding var newCommentText: String
    @Binding var isSubmittingComment: Bool
    let selectComments: () -> Void
    @FocusState private var composing: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let loading = (model.isLoading || model.commentsLoading) && model.comments.isEmpty
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: PaladalaTheme.Spacing.s))
            : AnyLayout(HStackLayout(spacing: PaladalaTheme.Spacing.m))
        layout {
            if typeSize.isAccessibilitySize {
                Text("\(model.displayedCommentCount) 則評論")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            commentSortPicker.fixedSize()
            if model.commentsErrorMessage == nil && !loading {
                commentInputField
            } else if loading {
                ProgressView().controlSize(.small)
            }
        }
        if let error = model.commentsErrorMessage {
            ErrorBanner(message: error) {
                Haptics.tap()
                Task { await model.loadComments(repository: repository) }
            }
        } else if loading {
            CommentSkeletonRows()
        } else if model.comments.isEmpty {
            ContentUnavailableView("暫無公開評論", systemImage: "text.bubble")
        } else {
            ForEach(model.comments) { comment in
                CommentRow(comment: comment, video: model.detail, repository: repository, model: model)
                    .padding(.bottom, PaladalaTheme.Spacing.l)
                    .overlay(alignment: .bottom) { Divider() }
            }
            loadMoreFooter
        }
    }

    private var commentSortPicker: some View {
        let selected = CommentSort(rawValue: storedCommentSort) ?? .hot
        return Menu {
            ForEach(CommentSort.allCases) { sort in
                Button {
                    selectComments()
                    storedCommentSort = sort.rawValue
                    Task { await model.setCommentSort(sort, repository: repository) }
                } label: {
                    if selected == sort {
                        Label(sort.title, systemImage: "checkmark")
                    } else {
                        Text(sort.title)
                    }
                }
            }
        } label: {
            HStack(spacing: PaladalaTheme.Spacing.xs) {
                Text(selected.title)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.commentsLoading || model.commentsLoadingMore)
        .accessibilityLabel("評論排序")
        .accessibilityValue(selected.title)
    }

    private var loadMoreFooter: some View {
        Group {
            if model.commentsHasMore {
                HStack {
                    Spacer()
                    if model.commentsLoadingMore {
                        ProgressView()
                            .controlSize(.small)
                        Text("載入中…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            Task { await model.loadMoreComments(repository: repository) }
                        } label: {
                            Label("載入更多評論", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(PaladalaGlassButtonStyle(materialDesign: materialDesign))
                    }
                    Spacer()
                }
                .padding(.vertical, 12)
            } else if !model.comments.isEmpty {
                Text("已顯示 \(model.comments.count) 則主評論")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
    }

    private var commentInputField: some View {
        HStack(spacing: PaladalaTheme.Spacing.s) {
            TextField("說點什麼…", text: $newCommentText, axis: .vertical)
                .focused($composing)
                .onChange(of: composing) { _, focused in
                    // The keyboard can switch a tall sidebar back to three tabs.
                    if focused { selectComments() }
                }
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .padding(.horizontal, PaladalaTheme.Spacing.l)
                .padding(.vertical, PaladalaTheme.Spacing.s)
                .frame(minHeight: 44)
                .background(.quaternary.opacity(0.65), in: .rect(cornerRadius: 22))
                .disabled(isSubmittingComment)
            Button {
                isSubmittingComment = true
                Task {
                    if await model.submitComment(repository: repository, message: newCommentText) {
                        newCommentText = ""
                        Haptics.success()
                    } else {
                        Haptics.error()
                    }
                    isSubmittingComment = false
                }
            } label: {
                if isSubmittingComment {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.up").font(.headline)
                }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .accessibilityLabel(L10n.video.publish)
            .disabled(newCommentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmittingComment)
        }
    }
}

private struct VideoRecommendationsSection: View {
    @ObservedObject var model: VideoDetailViewModel
    let repository: PaladalaRepository
    @Binding var autoPlayNext: Bool
    @Environment(\.tabletVideoLandscape) private var tabletLandscape
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if model.relatedVideos.isEmpty {
            if model.isLoading || model.relatedVideosLoading {
                ProgressView("正在載入推薦影片…")
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                ContentUnavailableView {
                    Label("暫無推薦影片", systemImage: "play.rectangle.on.rectangle")
                } actions: {
                    Button("重新載入") {
                        Task { await model.loadRelatedVideos(repository: repository) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        } else {
            if !tabletLandscape || typeSize.isAccessibilitySize {
                Toggle("自動播放下一部", isOn: $autoPlayNext)
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
                    .tint(Color.accentColor)
            }
            ForEach(model.relatedVideos) { related in
                NavigationLink(value: related) {
                    RelatedVideoCard(video: related, isNextUp: related.id == model.nextUpVideoID)
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
            }
        }
    }
}

private struct CommentRow: View {
    let comment: BiliComment
    let video: BiliVideo
    let repository: PaladalaRepository
    let model: VideoDetailViewModel
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        DiscussionCommentContent(comment: comment, openReplies: openReplies, like: likeComment) {
            if !comment.replies.isEmpty || comment.replyCount > 0 {
                VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                    ForEach(comment.replies) { reply in
                        NestedReplyRow(comment: reply)
                    }

                    if comment.replyCount > 0 {
                        HStack(spacing: PaladalaTheme.Spacing.s) {
                            Text("檢視全部 \(comment.replyCount) 條回覆")
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.forward")
                                .accessibilityHidden(true)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(PaladalaTheme.Spacing.m)
                .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: PaladalaTheme.Spacing.m))
            }
        }
    }

    private var openReplies: (() -> Void)? {
        guard comment.replyCount > 0 else { return nil }
        return { router.openReplies(video: video, root: comment) }
    }

    private func likeComment() {
        Haptics.tap()
        Task {
            await model.performCommentAction(repository: repository, rpid: comment.id, actionType: "like")
            Haptics.success()
        }
    }
}

private struct NestedReplyRow: View {
    let comment: BiliComment

    var body: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) {
            HStack(spacing: PaladalaTheme.Spacing.s) {
                Text(comment.authorName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                if comment.likeCount > 0 {
                    Spacer(minLength: 0)
                    Label(comment.likeCount.compactCount, systemImage: "hand.thumbsup")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text(comment.message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct CommentSkeletonRows: View {
    var body: some View {
        VStack(spacing: PaladalaTheme.Spacing.m) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                    HStack(spacing: PaladalaTheme.Spacing.s) {
                        Circle()
                            .fill(.quaternary)
                            .frame(width: 36, height: 36)
                        Capsule()
                            .fill(.quaternary)
                            .frame(width: 120, height: 12)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)

                    Capsule()
                        .fill(.quaternary)
                        .frame(height: 12)
                    Capsule()
                        .fill(.quaternary)
                        .frame(maxWidth: 210)
                        .frame(height: 12)
                }
                .padding(.bottom, PaladalaTheme.Spacing.l)
                .overlay(alignment: .bottom) { Divider() }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Applies `.navigationTransition(.zoom(sourceID:in:))` only
/// when a namespace is available AND the runtime OS is iOS 18+
/// (the API was introduced in iOS 18). On iOS 17 the modifier is
/// a no-op and the system cross-fade is used.
private struct HeroDestinationModifier: ViewModifier {
    let videoID: String
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace, #available(iOS 18, *) {
            content.navigationTransition(.zoom(sourceID: videoID, in: namespace))
        } else {
            content
        }
    }
}

/// Applies Liquid Glass background to the video detail toolbar.
private struct VideoDetailToolbarGlassModifier: ViewModifier {
    let materialDesign: MaterialDesign

    func body(content: Content) -> some View {
        if materialDesign == .liquidGlass {
            content.paladalaNavBarGlass(.liquidGlass)
        } else {
            content
        }
    }
}

/// A compact row fits both the narrow side panel and the phone feed.
private struct RelatedVideoCard: View {
    let video: BiliVideo
    let isNextUp: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.tabletVideoLandscape) private var tabletLandscape

    var body: some View {
        let featured = tabletLandscape && isNextUp
        let layout = featured || typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: PaladalaTheme.Spacing.s))
            : AnyLayout(HStackLayout(spacing: PaladalaTheme.Spacing.m))
        layout {
            Rectangle()
                .fill(.clear)
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .containerRelativeFrame(.horizontal) { width, _ in
                    if tabletLandscape {
                        return featured || typeSize.isAccessibilitySize ? width : min(132, width * 0.36)
                    }
                    return typeSize.isAccessibilitySize ? min(480, max(0, width - 32)) : min(172, width * 0.36)
                }
                .overlay { ResilientImage(url: video.coverURL, maximumPixelSize: featured ? 900 : 480) }
                .clipShape(.rect(cornerRadius: featured ? 16 : 10))
                .overlay(alignment: .topLeading) {
                    if featured && !typeSize.isAccessibilitySize {
                        Label("接下來播放", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.62), in: Capsule())
                            .padding(10)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if video.duration > 0 {
                        Text(video.duration.mmss)
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: Capsule())
                            .padding(5)
                    }
                }
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) {
                if isNextUp && (!featured || typeSize.isAccessibilitySize) {
                    Label("接下來播放", systemImage: "play.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(video.title)
                    .font(featured ? .headline : .subheadline.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                let credits = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 8))
                credits {
                    Text(video.ownerName).lineLimit(1)
                    Label(video.viewCount.compactCount, systemImage: "play.fill")
                        .imageScale(.small)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .padding(.bottom, featured ? 6 : 0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Transient banner shown under the player action bar after a
/// 投币 attempt.  Renders the upstream reason on failure or a
/// success line on success, auto-dismisses via the
/// `scheduleCoinToastDismiss()` task on the parent view.  The
/// banner uses `.move(edge:).combined(with: .opacity)` so it
/// slides up + fades in and reverses on dismiss — the same
/// contract used elsewhere in the app for transient chrome.
private struct CoinToastBanner: View {
    let text: String

    var body: some View {
        HStack(spacing: PaladalaTheme.Spacing.s) {
            Image(systemName: "bitcoinsign.circle.fill")
                .foregroundStyle(.tint)
            Text(text)
                .font(.footnote.weight(.semibold))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, PaladalaTheme.Spacing.m)
        .padding(.vertical, PaladalaTheme.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .paladalaCardSurface(
            .liquidGlass,
            cornerRadius: PaladalaTheme.Spacing.m,
            stroke: PaladalaTheme.biliPink.opacity(0.45)
        )
        .foregroundStyle(.primary)
    }
}

/// Tiny value type used as the `.sheet(item:)` payload so the
/// resume-prompt sheet can present a single chunk of state.
/// `.id` is the timestamp; SwiftUI's `.sheet(item:)` requires
/// `Identifiable`.
private struct ResumePromptChoice: Identifiable, Hashable {
    let seconds: Double
    var id: Double { seconds }
}

/// PR-4 (M3) "Continue from where you left off" sheet.  Lifted
/// out of `VideoDetailView.body` so the latter stays under the
/// SwiftUI type-checker budget.  Always renders "重新播放" as the
/// secondary action — premium apps all leave that path explicit
/// rather than absorbing it into "继续观看".
private struct ResumePromptSheet: View {
    let seconds: Double
    let onContinue: () -> Void
    let onRestart: () -> Void
    let onDismiss: () -> Void

    @AppStorage("paladala.materialDesign") private var materialDesign: MaterialDesign = .liquidGlass

    private var mmss: String {
        let total = max(0, Int(seconds))
        let mm = total / 60
        let ss = total % 60
        return String(format: "%02d:%02d", mm, ss)
    }

    var body: some View {
        VStack(spacing: 16) {
            Capsule()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 36, height: 5)
                .padding(.top, 8)
            Text("繼續觀看 \(mmss)？")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("上次你看到這裡了，要不要接著看？")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 12) {
                Button {
                    onDismiss()
                } label: {
                    Text("重新播放")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button {
                    onContinue()
                } label: {
                    Text("繼續觀看")
                        .frame(maxWidth: .infinity)
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        .padding(.vertical, 4)
        .paladalaCardSurface(materialDesign)
    }
}

/// PR-4 (M3) wrapper that keeps the resume-prompt sheet
/// decoupled from the parent body so `VideoDetailView.body`
/// stays under the SwiftUI type-checker budget.  See the
/// companion `HomeSearchModifier` from PR-2 for the same
/// pattern applied to the home search field.
private struct ResumePromptSheetModifier: ViewModifier {
    @Binding var seconds: Double?
    let bvid: String
    let continueAction: () -> Void
    let restartAction: () -> Void

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { seconds.map { ResumePromptChoice(seconds: $0) } },
            set: { seconds = $0?.seconds }
        )) { choice in
            ResumePromptSheet(
                seconds: choice.seconds,
                onContinue: continueAction,
                onRestart: restartAction,
                onDismiss: { seconds = nil }
            )
            .presentationDetents([.height(220)])
            .presentationDragIndicator(.visible)
            .paladalaSheetGlass()
        }
    }
}
