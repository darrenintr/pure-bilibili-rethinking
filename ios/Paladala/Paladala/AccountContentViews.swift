import SwiftUI

@MainActor
final class DynamicFeedViewModel: ObservableObject {
    enum Phase {
        case initial, refreshing, ready, loadingMore, refreshFailed, paginationFailed, needsLogin
    }

    @Published private(set) var posts: [DynamicPost] = []
    @Published private(set) var phase: Phase = .initial
    private var nextOffset: String?
    private var generation = GenerationGuard()
    private let fetch: (String) async throws -> DynamicFeedPage

    var hasMore: Bool { nextOffset != nil }

    init(fetch: @escaping (String) async throws -> DynamicFeedPage) {
        self.fetch = fetch
    }

    func refresh() async {
        // A refresh supersedes an in-flight page, but leaves the old timeline
        // and its cursor usable if the new request fails.
        let request = generation.bump()
        phase = .refreshing
        await load(offset: "", request: request)
    }

    func loadMore() async {
        guard let nextOffset, phase == .ready || phase == .paginationFailed || phase == .refreshFailed else { return }
        phase = .loadingMore
        await load(offset: nextOffset, request: generation.current)
    }

    private func load(offset: String, request: UInt64) async {
        do {
            let page = try await fetch(offset)
            guard generation.isCurrent(request) else { return }
            try Task.checkCancellation()
            if page.needsLogin {
                posts = []
                nextOffset = nil
                phase = .needsLogin
                return
            }
            var seen = offset.isEmpty ? Set<String>() : Set(posts.map(\.id))
            let items = page.items.filter { seen.insert($0.id).inserted }
            if offset.isEmpty {
                posts = items
            } else {
                posts.append(contentsOf: items)
            }
            nextOffset = page.hasMore && !page.nextOffset.isEmpty && page.nextOffset != offset
                ? page.nextOffset : nil
            phase = .ready
        } catch {
            guard generation.isCurrent(request) else { return }
            if Task.isCancelled || error is CancellationError {
                phase = posts.isEmpty ? .initial : .ready
            } else {
                phase = offset.isEmpty ? .refreshFailed : .paginationFailed
            }
        }
    }
}

@MainActor
final class HistoryListViewModel: ObservableObject {
    @Published var items: [HistoryEntry] = []
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var hasMore = true

    private var nextCursor: HistoryCursorState?

    func load(repository: PaladalaRepository) async {
        isLoading = true
        errorMessage = nil
        do {
            let page = try await repository.history()
            items = page.items
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            items = []
            nextCursor = nil
            hasMore = false
            errorMessage = "歷史記錄載入失敗"
        }
        isLoading = false
    }

    func loadMore(repository: PaladalaRepository) async {
        guard !isLoading, !isLoadingMore, hasMore, let cursor = nextCursor else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await repository.history(cursor: cursor)
            let seen = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { !seen.contains($0.id) })
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
        } catch {
            errorMessage = "歷史記錄載入更多失敗"
        }
    }
}

@MainActor
final class FavoriteFoldersViewModel: ObservableObject {
    @Published var folders: [FavoriteFolderSummary] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    func load(repository: PaladalaRepository, mid: Int64) async {
        isLoading = true
        errorMessage = nil
        do {
            folders = try await repository.favoriteFolders(mid: mid)
        } catch {
            folders = []
            errorMessage = "收藏夾載入失敗"
        }
        isLoading = false
    }
}

@MainActor
final class FavoriteFolderVideosViewModel: ObservableObject {
    @Published var title = "收藏夾"
    @Published var videos: [BiliVideo] = []
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var hasMore = true

    private var page = 1

    func load(repository: PaladalaRepository, mediaID: Int64) async {
        isLoading = true
        errorMessage = nil
        page = 1
        do {
            let result = try await repository.favoriteVideos(mediaID: mediaID, page: page)
            title = result.title
            videos = result.videos
            hasMore = result.hasMore
        } catch {
            videos = []
            hasMore = false
            errorMessage = "收藏內容載入失敗"
        }
        isLoading = false
    }

    func loadMore(repository: PaladalaRepository, mediaID: Int64) async {
        guard !isLoading, !isLoadingMore, hasMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        page += 1
        do {
            let result = try await repository.favoriteVideos(mediaID: mediaID, page: page)
            let seen = Set(videos.map(\.id))
            videos.append(contentsOf: result.videos.filter { !seen.contains($0.id) })
            hasMore = result.hasMore
        } catch {
            page = max(1, page - 1)
            errorMessage = "收藏內容載入更多失敗"
        }
    }
}

@MainActor
final class WatchLaterViewModel: ObservableObject {
    @Published var videos: [BiliVideo] = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    func load(repository: PaladalaRepository) async {
        isLoading = true
        errorMessage = nil
        do {
            videos = try await repository.watchLaterVideos()
        } catch {
            videos = []
            errorMessage = "稍後再看載入失敗"
        }
        isLoading = false
    }
}

struct HistoryListView: View {
    let repository: PaladalaRepository
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var authStore: AuthStore
    @StateObject private var model = HistoryListViewModel()

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(
                    message: error,
                    retry: { Task { await model.load(repository: repository) } },
                    primary: authStore.activeAccount == nil
                        ? .init(label: "登入", action: { router.openLogin() })
                        : nil
                )
                    .paladalaListRowChrome()
            }
            ForEach(model.items) { entry in
                Button {
                    Haptics.tap()
                    var video = entry.video
                    video.resumeTime = Double(entry.progress)
                    router.openVideo(video)
                } label: {
                    VideoListRow(video: entry.video, subtitle: historySubtitle(entry))
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .paladalaListRowChrome()
                .videoContextMenu(for: entry.video, repository: repository, isHistoryRow: true)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        NotificationCenter.default.post(
                            name: .historyDidRemove,
                            object: entry.video
                        )
                        model.items.removeAll { $0.video.id == entry.video.id }
                        Haptics.tap()
                    } label: {
                        Label("從歷史記錄中移除", systemImage: "trash")
                    }
                }
                .swipeActions(edge: .leading) {
                    Button {
                        Task {
                            do {
                                try await repository.addToWatchLater(video: entry.video)
                                Haptics.success()
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("稍後再看", systemImage: "clock.badge.checkmark")
                    }
                    .tint(PaladalaTheme.biliPink)
                }
                .onAppear {
                    if model.items.isNearEnd(entry, within: 5) {
                        Task { await model.loadMore(repository: repository) }
                    }
                }
            }
            if model.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .paladalaListRowChrome()
            }
        }
        .paladalaListChrome()
        .navigationTitle("歷史記錄")
        .task { await model.load(repository: repository) }
        .refreshable { await model.load(repository: repository) }
        .onReceive(NotificationCenter.default.publisher(for: .historyDidRemove)) { note in
            // The context menu posts the offending `BiliVideo`. Drop
            // any matching entry from the local cache so the row
            // disappears immediately; the next refresh will reconcile
            // with the server.
            if let video = note.object as? BiliVideo {
                model.items.removeAll { $0.video.id == video.id }
                Haptics.tap()
            }
        }
    }

    private func historySubtitle(_ entry: HistoryEntry) -> String {
        if entry.progress > 0 {
            return "看到 \(entry.progress.mmss) · \(entry.video.ownerName)"
        }
        return entry.video.ownerName
    }
}

struct WatchLaterListView: View {
    let repository: PaladalaRepository
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var authStore: AuthStore
    @StateObject private var model = WatchLaterViewModel()

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(
                    message: error,
                    retry: { Task { await model.load(repository: repository) } },
                    primary: authStore.activeAccount == nil
                        ? .init(label: "登入", action: { router.openLogin() })
                        : nil
                )
                    .paladalaListRowChrome()
            }
            ForEach(model.videos) { video in
                Button {
                    Haptics.tap()
                    router.openVideo(video)
                } label: {
                    VideoListRow(video: video, subtitle: video.ownerName)
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .paladalaListRowChrome()
                .videoContextMenu(for: video, repository: repository, isWatchLaterRow: true)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        Task {
                            do {
                                try await repository.removeFromWatchLater(video: video)
                                model.videos.removeAll { $0.id == video.id }
                                Haptics.success()
                            } catch {
                                Haptics.error()
                            }
                        }
                    } label: {
                        Label("從稍後再看中移除", systemImage: "clock.badge.xmark")
                    }
                }
            }
        }
        .paladalaListChrome()
        .navigationTitle("稍後再看")
        .task { await model.load(repository: repository) }
        .refreshable { await model.load(repository: repository) }
        .onReceive(NotificationCenter.default.publisher(for: .watchLaterDidChange)) { _ in
            Task { await model.load(repository: repository) }
        }
    }
}

struct FavoriteFoldersView: View {
    let repository: PaladalaRepository
    let mid: Int64
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var authStore: AuthStore
    @StateObject private var model = FavoriteFoldersViewModel()

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(
                    message: error,
                    retry: { Task { await model.load(repository: repository, mid: mid) } },
                    primary: authStore.activeAccount == nil
                        ? .init(label: "登入", action: { router.openLogin() })
                        : nil
                )
                    .paladalaListRowChrome()
            }
            ForEach(model.folders) { folder in
                NavigationLink {
                    FavoriteFolderVideosView(repository: repository, folder: folder)
                } label: {
                    FavoriteFolderRow(folder: folder)
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .paladalaListRowChrome()
            }
        }
        .paladalaListChrome()
        .navigationTitle("我的收藏")
        .task { await model.load(repository: repository, mid: mid) }
    }
}

struct FavoriteFolderVideosView: View {
    let repository: PaladalaRepository
    let folder: FavoriteFolderSummary
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var authStore: AuthStore
    @StateObject private var model = FavoriteFolderVideosViewModel()

    var body: some View {
        List {
            if let error = model.errorMessage {
                ErrorBanner(
                    message: error,
                    retry: { Task { await model.load(repository: repository, mediaID: folder.id) } },
                    primary: authStore.activeAccount == nil
                        ? .init(label: "登入", action: { router.openLogin() })
                        : nil
                )
                    .paladalaListRowChrome()
            }
            ForEach(model.videos) { video in
                Button {
                    Haptics.tap()
                    router.openVideo(video)
                } label: {
                    VideoListRow(video: video, subtitle: video.ownerName)
                }
                .buttonStyle(PaladalaPressBounceButtonStyle())
                .paladalaListRowChrome()
                .onAppear {
                    if model.videos.isNearEnd(video, within: 5) {
                        Task { await model.loadMore(repository: repository, mediaID: folder.id) }
                    }
                }
            }
            if model.isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .paladalaListRowChrome()
            }
        }
        .paladalaListChrome()
        .navigationTitle(model.title)
        .task { await model.load(repository: repository, mediaID: folder.id) }
        .refreshable { await model.load(repository: repository, mediaID: folder.id) }
    }
}

private struct FavoriteFolderRow: View {
    let folder: FavoriteFolderSummary

    var body: some View {
        HStack(spacing: PaladalaTheme.Spacing.m) {
            ResilientImage(url: folder.coverURL, maximumPixelSize: 360)
                .frame(width: 88, height: 56)
                .clipShape(.rect(cornerRadius: PaladalaTheme.Spacing.s))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) {
                Text(folder.title)
                    .font(PaladalaTheme.FontRole.cardTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text("\(folder.mediaCount) 個內容")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !folder.ownerName.isEmpty {
                    Text(folder.ownerName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct VideoListRow: View {
    let video: BiliVideo
    let subtitle: String

    var body: some View {
        HStack(spacing: PaladalaTheme.Spacing.m) {
            ResilientImage(url: video.coverURL, maximumPixelSize: 480)
                .frame(width: 112, height: 70)
                .clipShape(.rect(cornerRadius: PaladalaTheme.Spacing.s))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) {
                Text(video.title)
                    .font(PaladalaTheme.FontRole.cardTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: PaladalaTheme.Spacing.s) {
                    Label(video.viewCount.compactCount, systemImage: "play.fill")
                    Label(video.danmakuCount.compactCount, systemImage: "text.bubble")
                    Label(video.replyCount.compactCount, systemImage: "text.bubble.fill")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
