import SwiftUI

/// Dedicated search tab content, wired to the iOS 26 native
/// `Tab(role: .search)` — the magnifier in the tab bar expands
/// with the system's Liquid Glass morph and auto-focuses this
/// view's `.searchable` field. This is the Apple Music /
/// Podcasts search model: search is its own destination instead
/// of a field embedded in the home feed's nav bar.
struct SearchTabView: View {
    let repository: PaladalaRepository
    var heroNamespace: Namespace.ID? = nil
    @EnvironmentObject private var router: AppRouter
    @StateObject private var model = HomeViewModel()
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private func consumePendingSearchQuery() {
        guard !router.pendingSearchQuery.isEmpty else { return }
        let query = router.pendingSearchQuery
        router.pendingSearchQuery = ""
        model.submitSearch(query, repository: repository)
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: PaladalaTheme.Spacing.section, alignment: .top),
              count: horizontalSizeClass == .regular ? 3 : 2)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: PaladalaTheme.Spacing.section) {
                if !model.searchUsers.isEmpty {
                    SearchUserResultsStrip(users: model.searchUsers)
                        .padding(.bottom, 2)
                }
                if model.videos.isEmpty {
                    if model.isLoading || model.isLoadingSearchUsers {
                        ProgressView("搜尋中…")
                            .padding(.top, 80)
                    } else if let error = model.errorMessage {
                        ContentUnavailableView(
                            "搜尋失敗",
                            systemImage: "exclamationmark.triangle",
                            description: Text(error)
                        )
                        .padding(.top, 80)
                    } else if model.submittedSearchQuery.isEmpty {
                        ContentUnavailableView(
                            "搜尋",
                            systemImage: "magnifyingglass",
                            description: Text("輸入關鍵字搵影片、UP 主")
                        )
                        .padding(.top, 80)
                    } else if model.searchUsers.isEmpty {
                        ContentUnavailableView(
                            "冇結果",
                            systemImage: "magnifyingglass",
                            description: Text("試下其他關鍵字")
                        )
                        .padding(.top, 80)
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: PaladalaTheme.Spacing.section) {
                        ForEach(model.videos) { video in
                            VideoCard(
                                video: video,
                                repository: repository,
                                heroNamespace: heroNamespace,
                                action: { router.openVideo(video) }
                            )
                            .frame(maxWidth: .infinity)
                            .onAppear {
                                if model.videos.isNearEnd(video, within: 4) {
                                    model.loadMoreSearchResults(repository: repository)
                                }
                            }
                        }
                    }
                    .paladalaGlassGroup()
                    if model.isLoadingMore {
                        ProgressView().padding()
                    }
                }
            }
            .padding(.horizontal, PaladalaTheme.Spacing.content)
            .padding(.vertical, PaladalaTheme.Spacing.section)
        }
        .paladalaBackdrop()
        .onAppear {
            consumePendingSearchQuery()
        }
        .onDisappear {
            model.clearSuggestions()
        }
        .onChange(of: router.pendingSearchQuery) { _, _ in
            // `onAppear` never re-fires while the search root stays
            // visible, so keyword deep links arriving mid-session
            // would otherwise sit in `pendingSearchQuery` forever.
            consumePendingSearchQuery()
        }
        .paladalaTabTitle(.search)
        .searchable(
            text: Binding(
                get: { model.searchQuery },
                set: { model.updateSearchQuery($0, repository: repository) }
            ),
            placement: .automatic,
            prompt: "搜尋影片、UP 主"
        )
        .onSubmit(of: .search) {
            model.submitSearch(model.searchQuery, repository: repository)
        }
        .searchSuggestions {
            ForEach(model.searchSuggestions, id: \.self) { suggestion in
                Text(suggestion)
                    .searchCompletion(suggestion)
            }
        }
    }
}
