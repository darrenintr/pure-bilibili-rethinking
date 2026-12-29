import ImageIO
import SwiftUI

extension RandomAccessCollection where Element: Identifiable {
    /// Check only the current page's trailing rows when a cell appears.
    /// A row from a previous refresh can appear after its index changed.
    func isNearEnd(_ item: Element, within count: Int) -> Bool {
        guard count > 0 else { return false }
        return suffix(count).contains { $0.id == item.id }
    }
}

struct VideoCard: View {
    let video: BiliVideo
    let action: () -> Void
    /// Optional repository reference so the long-press context menu
    /// can call `addToWatchLater` / `removeFromWatchLater`. Call
    /// sites that don't have a repository (previews, tests) pass
    /// `nil` and the context menu's watch-later action is hidden.
    let repository: PaladalaRepository?
    /// Optional namespace used for the hero / zoom navigation
    /// transition. When the parent view provides a `Namespace.ID`,
    /// the cover image is registered as a `matchedTransitionSource`
    /// so the `VideoDetailView` destination can zoom out of the
    /// card on push and back into it on pop. Call sites that
    /// don't care about the transition (previews, in-account
    /// rows) pass `nil` and the cover renders as before.
    let heroNamespace: Namespace.ID?


    /// Convenience init for call sites that don't need the
    /// context menu or hero transition. Matches the original
    /// `init(video:action:)` signature so the existing call sites
    /// in `AccountContentViews.swift` and elsewhere don't have to
    /// change.
    init(video: BiliVideo, action: @escaping () -> Void) {
        self.video = video
        self.action = action
        self.repository = nil
        self.heroNamespace = nil
    }

    init(video: BiliVideo, repository: PaladalaRepository, heroNamespace: Namespace.ID? = nil, action: @escaping () -> Void) {
        self.video = video
        self.repository = repository
        self.heroNamespace = heroNamespace
        self.action = action
    }

    var body: some View {
        contentView
            .frame(maxWidth: .infinity)
            .buttonStyle(PaladalaPressBounceButtonStyle())
            .modifier(VideoContextMenuIfAvailable(video: video, repository: repository))
            // Impression fires once per card every time it enters
            // the visible viewport. For long feeds this can be
            // noisy; if analytics volume becomes a concern later,
            // swap this for a debounced / sampled impression hook
            // (e.g. only fire on first appearance per session,
            // keyed by bvid in a Set).
            .onAppear {
                Analytics.log("card_impression", ["bvid": video.id])
            }
    }

    private var contentView: some View {
        Button {
            Analytics.log("card_select", [
                "bvid": video.id,
                "duration": video.duration
            ])
            Haptics.tap()
            action()
        } label: {
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                coverImage
                    .modifier(HeroSourceModifier(videoID: video.id, namespace: heroNamespace))
                    .clipShape(RoundedRectangle(
                        cornerRadius: PaladalaTheme.IOSNative.cardRadius,
                        style: .continuous
                    ))
                    .overlay(alignment: .bottomTrailing) {
                        // 系統風格時長徽章：半透明黑底 + 白字，
                        // 不用黑底白字硬邊（避免跟卡片視覺衝突）。
                        Text(video.duration.mmss)
                            .font(PaladalaTheme.IOSNative.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.72), in: Capsule())
                            .padding(8)
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title)
                        .font(PaladalaTheme.IOSNative.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        // UP 頭像 placeholder — 20pt 圓形灰底 + 首字母
                        // 真正的頭像 URL 暫不在 BiliVideo 數據模型上，
                        // 後續加 ownerFaceURL 字段時可替換為 AsyncImage。
                        Circle()
                            .fill(Color.secondary.opacity(0.2))
                            .frame(width: 20, height: 20)
                            .overlay(
                                Text(String(video.ownerName.prefix(1)))
                                    .font(PaladalaTheme.IOSNative.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            )
                        Text(video.ownerName)
                            .font(PaladalaTheme.IOSNative.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Label(video.viewCount.compactCount, systemImage: "play.fill")
                        Text("·").foregroundStyle(.tertiary)
                        Label(video.danmakuCount.compactCount, systemImage: "text.bubble")
                        // 評論數只喺有數據時先顯示 — 推薦 feed API
                        // (rcmd) 嘅 stat 根本冇 reply field，
                        // 硬顯示會永久係 0，誤導用户以為條片冇留言。
                        if video.replyCount > 0 {
                            Text("·").foregroundStyle(.tertiary)
                            Label(video.replyCount.compactCount, systemImage: "text.bubble.fill")
                        }
                        if let date = video.publishDate {
                            Text("·").foregroundStyle(.tertiary)
                            Text(date.relativeDateLabel)
                        }
                    }
                    .font(PaladalaTheme.IOSNative.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                }
                .padding(.horizontal, PaladalaTheme.Spacing.m)
                .padding(.bottom, PaladalaTheme.Spacing.m)
            }
            .paladalaCardSurface(.liquidGlass)
            .contentShape(Rectangle())
        }
    }

    // A fixed aspect-ratio shape reserves space before the image arrives.
    private var coverImage: some View {
        Rectangle()
            .fill(.clear)
            .aspectRatio(16 / 10, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay(
                CoverImage(url: video.coverURL)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            )
            .clipped()
    }
}

/// Applies `.matchedTransitionSource` only when a namespace is
/// available AND the runtime OS is iOS 18+ (the API was
/// introduced in iOS 18). On iOS 17 the modifier is a no-op and
/// the destination `VideoDetailView` falls back to the system
/// cross-fade.
private struct HeroSourceModifier: ViewModifier {
    let videoID: String
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace, #available(iOS 18, *) {
            content.matchedTransitionSource(id: videoID, in: namespace)
        } else {
            content
        }
    }
}

/// Adds the long-press context menu only when a repository is
/// available. Falls back to a no-op modifier otherwise so the
/// `init(video:action:)` path stays free of a dependency.
private struct VideoContextMenuIfAvailable: ViewModifier {
    let video: BiliVideo
    let repository: PaladalaRepository?

    func body(content: Content) -> some View {
        if let repository {
            content.videoContextMenu(for: video, repository: repository)
        } else {
            content
        }
    }
}

struct LiveRoomCard: View {
    let room: BiliLiveRoom

    @EnvironmentObject private var router: AppRouter

    var body: some View {
        Button {
            Haptics.tap()
            router.openLive(room)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(.clear)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .overlay { CoverImage(url: room.coverURL) }
                    .clipShape(RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        Text("直播中")
                            .font(PaladalaTheme.FontRole.badge)
                            .foregroundStyle(.white)
                            .padding(.horizontal, PaladalaTheme.Spacing.s)
                            .padding(.vertical, PaladalaTheme.Spacing.xs)
                            .background(.red, in: Capsule())
                            .padding(PaladalaTheme.Spacing.s)
                    }
                VStack(alignment: .leading, spacing: 8) {
                    Text(room.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .topLeading)
                    Text("\(room.hostName) · \(room.areaName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Label("\(room.viewerCount.compactCount) 人觀看", systemImage: "person.2")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(PaladalaTheme.Spacing.m)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .paladalaCardSurface(.liquidGlass)
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
        .buttonStyle(PaladalaPressBounceButtonStyle())
    }
}

struct CoverImage: View {
    let url: URL?

    var body: some View {
        ResilientImage(url: url)
    }
}

struct ResilientImage: View {
    let url: URL?
    var maximumPixelSize: Int = 720

    private struct Resolution {
        let request: CoverImagePipeline.Request
        let image: UIImage?
    }

    @State private var resolution: Resolution?

    var body: some View {
        let request = url.map { CoverImagePipeline.Request(url: $0, maximumPixelSize: maximumPixelSize) }
        let current = resolution?.request == request ? resolution : nil

        ZStack {
            Rectangle()
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
            if let image = current?.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .clipped()
            } else if request == nil || current != nil {
                Image(systemName: "photo")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: request) {
            await load(for: request)
        }
    }

    private func load(for request: CoverImagePipeline.Request?) async {
        guard !Task.isCancelled else { return }
        if let resolution {
            // A lazy cell can reappear with the same resolved image.
            if resolution.request != request {
                self.resolution = nil
            } else if resolution.image != nil {
                return
            }
        }
        guard let request else { return }

        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            do {
                let image = try await CoverImagePipeline.shared.image(for: request)
                try Task.checkCancellation()
                resolution = Resolution(request: request, image: image)
                return
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if attempt < maxAttempts {
                    try? await Task.sleep(for: .milliseconds(250 * attempt))
                }
            }
        }
        resolution = Resolution(request: request, image: nil)
    }
}

actor CoverImagePipeline {
    static let shared: CoverImagePipeline = {
        let session = makeSession()
        return CoverImagePipeline { request in
            try await fetchImage(for: request, session: session)
        }
    }()

    struct Request: Hashable, Sendable {
        let url: URL
        let maximumPixelSize: Int

        init(url: URL, maximumPixelSize: Int) {
            self.url = url
            self.maximumPixelSize = min(1_200, max(96, maximumPixelSize))
        }

        var cacheKey: NSString {
            "\(url.absoluteString)#px=\(maximumPixelSize)" as NSString
        }
    }

    private struct Flight {
        let generation: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<UIImage, Error>]
    }

    private let memoryCache = NSCache<NSString, UIImage>()
    private let fetch: @Sendable (Request) async throws -> UIImage
    private var inFlight: [Request: Flight] = [:]

    init(fetch: @escaping @Sendable (Request) async throws -> UIImage) {
        self.fetch = fetch
        memoryCache.countLimit = 240
        memoryCache.totalCostLimit = 96 * 1_024 * 1_024
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(
            memoryCapacity: 32 * 1_024 * 1_024,
            diskCapacity: 256 * 1_024 * 1_024
        )
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        // Bumped from 6 to 12 — the feed lists fan out across
        // many distinct `i0/i1/...` Bilibili cover hosts, and
        // a single host rarely appears in more than 4–5 cells
        // at once.  The old limit stalled covers during fast
        // scroll on the Music grid where ~30 cells mount in a
        // single runloop tick.
        configuration.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: configuration)
    }

    func image(for request: Request) async throws -> UIImage {
        try Task.checkCancellation()
        if let cached = memoryCache.object(forKey: request.cacheKey) {
            return cached
        }

        let waiterID = UUID()
        let image = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<UIImage, Error>) in
                guard !Task.isCancelled else {
                    waiter.resume(throwing: CancellationError())
                    return
                }
                if let cached = memoryCache.object(forKey: request.cacheKey) {
                    waiter.resume(returning: cached)
                    return
                }
                addWaiter(waiter, id: waiterID, for: request)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID, for: request) }
        }
        try Task.checkCancellation()
        return image
    }

    private func addWaiter(_ waiter: CheckedContinuation<UIImage, Error>, id: UUID, for request: Request) {
        if inFlight[request] != nil {
            inFlight[request]?.waiters[id] = waiter
            return
        }

        let task = Task {
            let result: Result<UIImage, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await fetch(request))
            } catch {
                result = .failure(error)
            }
            finish(request, generation: id, with: result)
        }
        inFlight[request] = Flight(generation: id, task: task, waiters: [id: waiter])
    }

    private func cancelWaiter(id: UUID, for request: Request) {
        guard let waiter = inFlight[request]?.waiters.removeValue(forKey: id) else { return }
        if inFlight[request]?.waiters.isEmpty == true {
            inFlight.removeValue(forKey: request)?.task.cancel()
        }
        waiter.resume(throwing: CancellationError())
    }

    private func finish(_ request: Request, generation: UUID, with result: Result<UIImage, Error>) {
        // An abandoned fetch can finish after a new fetch for the same cover starts.
        guard inFlight[request]?.generation == generation,
              let flight = inFlight.removeValue(forKey: request) else { return }

        if case .success(let image) = result {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            memoryCache.setObject(image, forKey: request.cacheKey, cost: cost)
        }
        for waiter in flight.waiters.values {
            waiter.resume(with: result)
        }
    }

    nonisolated private static func fetchImage(
        for imageRequest: Request,
        session: URLSession
    ) async throws -> UIImage {
        var request = URLRequest(url: imageRequest.url)
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }

        guard let decoded = Self.downsample(
            data: data,
            maximumPixelSize: imageRequest.maximumPixelSize
        ) else {
            throw URLError(.cannotDecodeContentData)
        }
        return decoded
    }

    nonisolated private static func downsample(
        data: Data,
        maximumPixelSize: Int
    ) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
        ] as CFDictionary

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }
        return UIImage(cgImage: image)
    }
}

struct MetricPill: View {
    let systemImage: String
    let text: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }
}

/// Standard error / status banner.  The previous shape was
/// text-only — consumers dropped `ErrorBanner(message:)` into the
/// view tree and the user got a dead-end string.  Premium apps
/// always pair the error with an actionable row so the user has
/// somewhere to go from the failure state.  The two optional
/// closures defer to the caller: history / favorites pass
/// `retry: { Task { await model.load(...) } }`; auth-gated
/// surfaces pass `primary: ("登录", { router.openLogin() })`.
struct ErrorBanner: View {
    let message: String
    /// Optional retry button rendered to the right of the message.
    /// When nil and no `primary` action is supplied, the banner
    /// keeps the original text-only layout.
    let retry: (() -> Void)?
    /// Optional primary CTA (label + action). Rendered as a tinted
    /// button when present so it visually outranks the retry
    /// secondary action.
    let primary: PrimaryAction?

    /// Plain value type — the banner renders it as a `Button`
    /// inline rather than instantiating the type as a view.
    /// Not `Hashable` because `(() -> Void)` doesn't have a
    /// meaningful synthesis (would require Equatable on closures,
    /// which Swift forbids).  The `id` is unused — kept for
    /// forward-compat if the API grows to need it.
    struct PrimaryAction {
        let id = UUID()
        let label: String
        let action: () -> Void
    }

    init(message: String,
         retry: (() -> Void)? = nil,
         primary: ErrorBanner.PrimaryAction? = nil) {
        self.message = message
        self.retry = retry
        self.primary = primary
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let primary {
                Button {
                    Haptics.tap()
                    primary.action()
                } label: {
                    Text(primary.label)
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 36)
                        .padding(.horizontal, 16)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            }
            if retry != nil {
                Button {
                    Haptics.tap()
                    retry?()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 15, weight: .bold))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel("重試")
            }
        }
        .padding(12)
        .paladalaCardSurface(.liquidGlass, tint: Color(uiColor: .systemRed).opacity(0.10))
    }

}

// MARK: - Video context menu

/// Long-press actions shared by every video card surface. The
/// watch-later / share / open-in-browser actions all run in
/// fire-and-forget `Task`s; on failure the user gets a
/// `Haptics.error()` and the action silently no-ops (so a network
/// blip doesn't ruin the long-press experience). The
/// `isWatchLaterRow` / `isHistoryRow` flags surface destructive
/// removal actions on the corresponding list.
extension View {
    @ViewBuilder
    func videoContextMenu(
        for video: BiliVideo,
        repository: PaladalaRepository,
        isWatchLaterRow: Bool = false,
        isHistoryRow: Bool = false
    ) -> some View {
        // We need `isLoggedIn` to gate the watch-later action — but
        // `videoContextMenu(for:repository:)` is a free `View`
        // extension, not a view body, so we can't use
        // `@EnvironmentObject` here. Thread the boolean in via a
        // hidden helper view that reads the environment for us.
        // This avoids adding a `static let shared` to `AuthStore`
        // (which would conflict with the existing `@StateObject` in
        // `PaladalaApp`).
        self.modifier(VideoContextMenuModifier(
            video: video,
            repository: repository,
            isWatchLaterRow: isWatchLaterRow,
            isHistoryRow: isHistoryRow
        ))
    }
}

private struct VideoContextMenuModifier: ViewModifier {
    let video: BiliVideo
    let repository: PaladalaRepository
    let isWatchLaterRow: Bool
    let isHistoryRow: Bool

    @EnvironmentObject private var authStore: AuthStore
    @EnvironmentObject private var router: AppRouter

    /// Build the bv / av URL on demand.  `URL(string:)` is a
    /// cheap constructor (string interpolation + Unicode
    /// normalisation; no I/O), so the per-body rebuild cost
    /// is dominated by SwiftUI's diff machinery itself — a
    /// `lazy var` here would force a mutating getter on the
    /// struct (Swift rejects it because the modifier value
    /// is immutable at the call site), so we keep the
    /// straightforward `let` in `body`.
    private var videoURL: URL {
        URL(string: "https://www.bilibili.com/video/\(video.bvid.isEmpty ? "av\(video.aid)" : video.bvid)")!
    }

    func body(content: Content) -> some View {
        let url = videoURL
        let isLoggedIn = authStore.isLoggedIn
        content.contextMenu {
            // "查看 UP 主主页" appears whenever the row carries
            // a non-zero `ownerMid`. Search results now
            // populate `ownerMid` correctly (Bilibili's web
            // search endpoint exposes flat `mid` + `author`,
            // not `owner.mid` — see `VideoDTO.init(from:)`),
            // so this entry is reachable from every row.
            if video.ownerMid > 0 {
                Button {
                    Haptics.selection()
                    router.openUP(mid: video.ownerMid)
                } label: {
                    Label("檢視 UP 主主頁", systemImage: "person.crop.circle")
                }
                Divider()
            }
            if isLoggedIn {
                if !isWatchLaterRow {
                    Button {
                        Haptics.tap()
                        Task {
                            do {
                                try await repository.addToWatchLater(video: video)
                                Haptics.success()
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("稍後再看", systemImage: "clock.badge.checkmark")
                    }
                } else {
                    Button(role: .destructive) {
                        Haptics.tap()
                        Task {
                            do {
                                try await repository.removeFromWatchLater(video: video)
                                Haptics.success()
                                NotificationCenter.default.post(
                                    name: .watchLaterDidChange,
                                    object: video
                                )
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("從稍後再看中移除", systemImage: "clock.badge.xmark")
                    }
                }
                Menu {
                    Button {
                        Haptics.tap()
                        Task {
                            do {
                                try await repository.giveCoins(to: video, multiply: 1)
                                Haptics.success()
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("投 1 枚硬幣", systemImage: "bitcoinsign.circle")
                    }
                    Button {
                        Haptics.tap()
                        Task {
                            do {
                                try await repository.giveCoins(to: video, multiply: 2)
                                Haptics.success()
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("投 2 枚硬幣", systemImage: "bitcoinsign.circle.fill")
                    }
                } label: {
                    Label("投幣支援 UP 主", systemImage: "bitcoinsign.circle")
                }
            }
            Button {
                Haptics.tap()
                UIPasteboard.general.url = url
            } label: {
                Label("複製連結", systemImage: "doc.on.doc")
            }
            Button {
                Haptics.tap()
                UIApplication.shared.open(url)
            } label: {
                Label("瀏覽器開啟", systemImage: "safari")
            }
            ShareLink(item: url) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            if isHistoryRow {
                Divider()
                Button(role: .destructive) {
                    Haptics.tap()
                    // Local-only removal from the history list —
                    // the upstream "delete history" endpoint
                    // (`/x/v2/history/delete`) requires CSRF and is
                    // not currently exposed. Refresh the history
                    // list to clear it from the UI.
                    NotificationCenter.default.post(
                        name: .historyDidRemove,
                        object: video
                    )
                } label: {
                    Label("從歷史記錄中移除", systemImage: "trash")
                }
            }
        } preview: {
            VideoContextMenuPreview(video: video)
        }
    }
}

/// Compact preview shown when the user long-presses a card. Reuses
/// the cover image, the title, and a brief metadata row so the user
/// can confirm they're acting on the right video without committing
/// to a navigation. Width is pinned to 320pt to match the iOS
/// system context-menu preview size.
private struct VideoContextMenuPreview: View {
    let video: BiliVideo

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverImage(url: video.coverURL)
                .aspectRatio(16 / 10, contentMode: .fill)
                .frame(height: 180)
                .clipped()
            Text(video.title)
                .font(PaladalaTheme.FontRole.headline)
                .foregroundStyle(PaladalaTheme.ink)
                .lineLimit(2)
            Text(video.ownerName)
                .font(PaladalaTheme.FontRole.labelMono)
                .foregroundStyle(PaladalaTheme.mutedInk)
        }
        .padding(12)
        .background(PaladalaTheme.paper)
        .frame(width: 320)
    }
}

extension Notification.Name {
    /// Posted by the long-press "从稍后再看中移除" action. The
    /// Watch Later list view subscribes and reloads.
    static let watchLaterDidChange = Notification.Name("paladala.watchLater.didChange")
    /// Posted by the long-press "从历史记录中移除" action. The
    /// History list view subscribes and removes the entry locally.
    static let historyDidRemove = Notification.Name("paladala.history.didRemove")
}

// MARK: - Skeletons

/// Static loading placeholders use the same geometry and fill as the feed.
struct SkeletonGrid: View {
    var columns: Int = 2
    var cardCount: Int = 6
    var columnSpacing: CGFloat = 12
    var rowSpacing: CGFloat = 12


    var body: some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: columnSpacing),
                count: columns
            ),
            spacing: rowSpacing
        ) {
            ForEach(0..<cardCount, id: \.self) { _ in
                SkeletonCard()
                    .background(PaladalaTheme.cardBackground, in: RoundedRectangle(
                        cornerRadius: PaladalaTheme.cardRadius, style: .continuous
                    ))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("載入中")
    }
}

// MARK: - Bangumi loading / error surfaces
//
// `BangumiHomeView` (timeline) and `BangumiSeasonDetailView`
// (per-season detail) both render a "load → error → empty"
// state machine against `repository.bangumiTimeline(...)` and
// `repository.pgcSeason(...)`.  The three surfaces were
// duplicated wholesale — `loadingView` was identical, the
// `errorView`s differed only by an optional Safari fallback
// button.  Extracting them here collapses ~80 lines per view
// into a single source of truth so a styling change in one
// place can't drift from the other.

/// Loading placeholder for any Bangumi surface.  Renders the
/// paper-canvas spinner + "加载中…" caption used by both
/// `BangumiHomeView` and `BangumiSeasonDetailView`.
struct BangumiLoadingView: View {
    var body: some View {
        VStack {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(PaladalaTheme.ink)
            Text("載入中…")
                .font(PaladalaTheme.FontRole.bodySmall)
                .foregroundStyle(PaladalaTheme.mutedInk)
                .padding(.top, PaladalaTheme.Spacing.s)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PaladalaTheme.canvas)
    }
}

/// Error surface for any Bangumi surface.  Mandatory `message`
/// is rendered below the warning glyph; `retry` is wired to a
/// plain bordered "重试" button.  Pass `fallback` to render the
/// secondary "在 Safari 打开" affordance used by
/// `BangumiSeasonDetailView` when the in-app PGC player
/// upstream gates the request (-10403 区域限制 etc.).
struct BangumiErrorView: View {
    let message: String
    let retry: () -> Void
    /// Optional secondary action label + closure.  When
    /// non-nil, a "在 Safari 打开" button is rendered next
    /// to "重试" so the user has a fallback path even when
    /// the in-app player can't bind.
    let fallback: (label: String, action: () -> Void)?

    init(
        message: String,
        retry: @escaping () -> Void,
        fallback: (label: String, action: () -> Void)? = nil
    ) {
        self.message = message
        self.retry = retry
        self.fallback = fallback
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(PaladalaTheme.biliPink)
            Text("載入失敗")
                .font(PaladalaTheme.FontRole.sectionHeader)
                .foregroundStyle(PaladalaTheme.ink)
            Text(message)
                .font(PaladalaTheme.FontRole.bodySmall)
                .foregroundStyle(PaladalaTheme.mutedInk)
                .multilineTextAlignment(.center)
            PaladalaGlassContainer(materialDesign: .liquidGlass, spacing: 4) {
                HStack(spacing: PaladalaTheme.Spacing.m) {
                    Button("重試", action: retry)
                        .paladalaButton(prominent: true)
                    if let fallback {
                        Button(fallback.label, action: fallback.action)
                            .paladalaButton()
                    }
                }
            }
        }
        .padding(PaladalaTheme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PaladalaTheme.canvas)
    }

}

struct SkeletonCard: View {
    private let fill = Color(uiColor: .tertiarySystemFill)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: .continuous)
                .fill(fill)
                .aspectRatio(16 / 10, contentMode: .fit)
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                Capsule().fill(fill).frame(height: 16)
                Capsule().fill(fill).frame(maxWidth: 144).frame(height: 14)
                Capsule().fill(fill).frame(maxWidth: 208).frame(height: 11)
            }
            .padding(PaladalaTheme.Spacing.m)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
