import SwiftUI

struct DynamicFeedView: View {
    let repository: PaladalaRepository
    /// Optional namespace for the hero / zoom navigation
    /// transition. Threaded down to attached `VideoCard`s
    /// inside dynamic posts.
    let heroNamespace: Namespace.ID?
    @EnvironmentObject private var router: AppRouter
    @StateObject private var model = DynamicFeedViewModel()

    private static let cardInsets = EdgeInsets(
        top: PaladalaTheme.Spacing.s,
        leading: PaladalaTheme.Spacing.content,
        bottom: PaladalaTheme.Spacing.s,
        trailing: PaladalaTheme.Spacing.content
    )

    init(repository: PaladalaRepository, heroNamespace: Namespace.ID? = nil) {
        self.repository = repository
        self.heroNamespace = heroNamespace
    }

    var body: some View {
        List {
            if model.isLoading && model.posts.isEmpty {
                ForEach(0..<5, id: \.self) { _ in
                    DynamicFeedSkeletonRow()
                        .listRowInsets(Self.cardInsets)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else if let error = model.errorMessage {
                ErrorBanner(message: error)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if model.posts.isEmpty {
                ContentUnavailableView {
                    Label("暫無動態", systemImage: "rectangle.stack.badge.minus")
                } description: {
                    Text("關注 UP 主後，他們的影片、專欄、番劇和開播提醒會出現在這裡。")
                } actions: {
                    Button {
                        Haptics.tap()
                        Task { await model.load(repository: repository) }
                    } label: {
                        Label("重試", systemImage: "arrow.clockwise")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, PaladalaTheme.Spacing.section)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(model.posts) { post in
                    VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
                        HStack(spacing: PaladalaTheme.Spacing.s) {
                            avatar(post)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(post.author)
                                    .font(PaladalaTheme.FontRole.cardTitle)
                                Text(post.timeLabel)
                                    .font(PaladalaTheme.FontRole.labelMono)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !post.text.isEmpty {
                            Text(post.text)
                                .font(PaladalaTheme.FontRole.bodySmall)
                        }
                        if let video = post.attachedVideo {
                            VideoCard(
                                video: video,
                                repository: repository,
                                heroNamespace: heroNamespace,
                                action: { router.openVideo(video) }
                            )
                            .frame(maxWidth: 360)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(PaladalaTheme.Spacing.content)
                    .paladalaCardSurface(.liquidGlass)
                    .listRowInsets(Self.cardInsets)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .onAppear {
                        if model.posts.isNearEnd(post, within: 5) {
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
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .paladalaBackdrop()
        .paladalaTabTitle(.dynamic)
        .task { await model.load(repository: repository) }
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
                .accessibilityLabel("重新整理動態")
            }
        }
    }

    @ViewBuilder
    private func avatar(_ post: DynamicPost) -> some View {
        if let url = post.authorAvatarURL {
            ResilientImage(url: url, maximumPixelSize: 160)
                .frame(width: 42, height: 42)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            Circle()
                .fill(Color.accentColor.opacity(0.14))
                .frame(width: 42, height: 42)
                .overlay(
                    Text(String(post.author.prefix(1)))
                        .font(PaladalaTheme.FontRole.cardTitle)
                        .foregroundStyle(Color.accentColor)
                )
                .accessibilityHidden(true)
        }
    }
}

/// Single-row skeleton for the dynamic feed. Avatar + 2 text bars.
private struct DynamicFeedSkeletonRow: View {
    var body: some View {
        HStack(alignment: .top, spacing: PaladalaTheme.Spacing.s) {
            Circle()
                .fill(PaladalaTheme.SemanticColor.surface)
                .frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
                Capsule()
                    .fill(PaladalaTheme.SemanticColor.surface)
                    .frame(width: 120, height: 12)
                Capsule()
                    .fill(PaladalaTheme.SemanticColor.surface)
                    .frame(maxWidth: .infinity)
                    .frame(height: 12)
            }
        }
        .padding(PaladalaTheme.Spacing.content)
        .paladalaCardSurface(.liquidGlass)
        .accessibilityHidden(true)
    }
}
