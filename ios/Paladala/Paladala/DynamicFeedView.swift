import SwiftUI

struct DynamicFeedView: View {
    let repository: PaladalaRepository
    var heroNamespace: Namespace.ID?
    @EnvironmentObject private var authStore: AuthStore

    var body: some View {
        // An account change must discard the previous timeline, including its
        // pending requests, scroll position and pagination cursor.
        DynamicTimeline(repository: repository, heroNamespace: heroNamespace)
            .id(authStore.activeAccount?.mid)
            .paladalaTabTitle(.dynamic)
    }
}

private struct DynamicTimeline: View {
    let repository: PaladalaRepository
    let heroNamespace: Namespace.ID?
    @StateObject private var model: DynamicFeedViewModel
    @EnvironmentObject private var authStore: AuthStore
    @EnvironmentObject private var router: AppRouter

    init(repository: PaladalaRepository, heroNamespace: Namespace.ID?) {
        self.repository = repository
        self.heroNamespace = heroNamespace
        _model = StateObject(wrappedValue: DynamicFeedViewModel(fetch: repository.dynamicFeed))
    }

    var body: some View {
        List {
            if model.posts.isEmpty {
                if model.phase == .initial || model.phase == .refreshing {
                    ForEach(0..<3, id: \.self) { _ in
                        DynamicPostSkeleton()
                            .timelineRow()
                    }
                }
            } else {
                if model.phase == .refreshFailed {
                    retry("未能更新動態") { await model.refresh() }
                        .timelineRow()
                }
                let authors = DynamicPost.recentAuthors(in: model.posts)
                if authors.count >= 3 {
                    DynamicAuthorStrip(authors: authors)
                        .timelineRow()
                }
                ForEach(model.posts) { post in
                    DynamicPostRow(post: post, repository: repository, heroNamespace: heroNamespace)
                        .timelineRow()
                        .onAppear {
                            if model.phase == .ready, model.posts.isNearEnd(post, within: 5) {
                                Task { await model.loadMore() }
                            }
                        }
                }
                footer
                    .timelineRow(separator: false)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemBackground))
        .overlay {
            if model.posts.isEmpty, model.phase != .initial, model.phase != .refreshing {
                DynamicFeedPlaceholder(
                    guest: model.phase == .needsLogin || (model.phase == .ready && !authStore.isLoggedIn),
                    failed: model.phase == .refreshFailed,
                    login: { router.isLoginSheetPresented = true },
                    retry: { Task { await model.refresh() } }
                )
            }
        }
        .task {
            if model.phase == .initial { await model.refresh() }
        }
        .refreshable {
            Haptics.medium()
            await model.refresh()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    Task { await model.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.phase == .refreshing)
                .accessibilityLabel("重新整理動態")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if model.phase == .loadingMore {
            ProgressView().frame(maxWidth: .infinity)
        } else if model.phase == .paginationFailed {
            retry("未能載入更多動態") { await model.loadMore() }
        } else if model.hasMore && (model.phase == .ready || model.phase == .refreshFailed) {
            // A page can contain only duplicates. Keep a way to advance
            // even when no new row can trigger onAppear.
            Button("載入更多動態") {
                Task { await model.loadMore() }
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .frame(maxWidth: .infinity)
        }
    }

    private func retry(_ message: String, action: @escaping @MainActor () async -> Void) -> some View {
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("重試") { Task { await action() } }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        }
        .font(.subheadline)
    }
}

private extension View {
    func timelineRow(separator: Bool = true) -> some View {
        VStack(spacing: 0) {
            self.padding(.vertical, PaladalaTheme.Spacing.l)
            if separator { Divider() }
        }
        .frame(maxWidth: DynamicPostRow.maxWidth)
        .frame(maxWidth: .infinity)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

extension DynamicPost {
    /// First appearance wins, so older pages cannot reorder the shortcuts.
    static func recentAuthors(in posts: [DynamicPost]) -> [DynamicPost] {
        var seen = Set<Int64>()
        var authors: [DynamicPost] = []
        for post in posts {
            guard let mid = post.authorMid, mid > 0, seen.insert(mid).inserted else { continue }
            authors.append(post)
            if authors.count == 12 { break }
        }
        return authors
    }
}

private struct DynamicAuthorStrip: View {
    let authors: [DynamicPost]
    @EnvironmentObject private var router: AppRouter
    @ScaledMetric(relativeTo: .caption) private var labelWidth: CGFloat = 64

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: PaladalaTheme.Spacing.m) {
                ForEach(authors, id: \.authorMid) { post in
                    Button {
                        if let mid = post.authorMid { router.openUP(mid: mid) }
                    } label: {
                        VStack(spacing: 6) {
                            DynamicAvatar(post: post, size: 52)
                                .padding(3)
                                .overlay {
                                    Circle().strokeBorder(Color.accentColor.gradient, lineWidth: 1.5)
                                }
                            Text(post.author)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(width: max(64, labelWidth))
                    }
                    .buttonStyle(PaladalaPressBounceButtonStyle())
                    .accessibilityLabel("查看\(post.author)的主頁")
                }
            }
        }
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
    }
}

private struct DynamicFeedPlaceholder: View {
    let guest: Bool
    let failed: Bool
    let login: () -> Void
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            VStack(spacing: PaladalaTheme.Spacing.xl) {
                if guest || !failed {
                    postcard
                } else {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
                Text(guest ? "登入後查看動態" : failed ? "動態載入失敗" : "暫無動態")
                    .font(.title2.bold())
            }
        } description: {
            Text(guest ? "在這裡追蹤你關注的 UP 主，看看他們最新的影片和圖文。"
                 : failed ? "請檢查網絡連線後再試。" : "關注的 UP 主發佈新影片或圖文後，就會在這裡顯示。")
                .frame(maxWidth: 300)
        } actions: {
            Button {
                Haptics.tap()
                if guest { login() } else { retry() }
            } label: {
                Text(guest ? "登入" : failed ? "重試" : "重新整理")
                    .font(.headline)
                    .frame(minWidth: 112)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
    }

    private var postcard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.indigo.opacity(0.16))
                .rotationEffect(.degrees(-12))
                .offset(x: -10, y: -3)
            VStack(alignment: .leading, spacing: 9) {
                RoundedRectangle(cornerRadius: 9)
                    .fill(LinearGradient(colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay {
                        Image(systemName: "play.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                    }
                HStack(spacing: 6) {
                    Circle().fill(.blue.opacity(0.25)).frame(width: 13, height: 13)
                    Capsule().fill(.secondary.opacity(0.25)).frame(width: 54, height: 6)
                }
            }
            .padding(9)
            .background(PaladalaTheme.cardBackground, in: .rect(cornerRadius: 16))
            .shadow(color: .indigo.opacity(0.18), radius: 10, y: 4)
            .rotationEffect(.degrees(7))
            .offset(x: 7)
        }
        .frame(width: 116, height: 100)
        .padding(.vertical, 12)
        .accessibilityHidden(true)
    }
}

#Preview("動態 · 未登入") {
    DynamicFeedPlaceholder(guest: true, failed: false, login: {}, retry: {})
}
