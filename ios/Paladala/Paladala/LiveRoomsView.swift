import SwiftUI

struct LiveRoomsView: View {
    let repository: PaladalaRepository
    @StateObject private var model = LiveViewModel()

    private struct Filter: Hashable {
        let areaID: Int?
        let sort: LiveSort
    }

    var body: some View {
        let filter = Filter(areaID: model.selectedArea?.id, sort: model.sort)
        VStack(spacing: 0) {
            if !model.areas.isEmpty {
                LiveAreaBar(areas: model.areas, selected: model.selectedArea, select: model.select(area:))
            }
            ScrollView {
                VStack(spacing: 16) {
                    if let error = model.errorMessage, !model.rooms.isEmpty {
                        ErrorBanner(message: error)
                    }
                    if model.rooms.isEmpty && model.didLoad && !model.isLoading {
                        unavailable
                    } else {
                        LiveRoomGrid(
                            rooms: model.rooms,
                            showFeatured: model.selectedArea == nil && model.sort == .popular
                        )
                        pagination
                    }
                }
                .padding(.horizontal, PaladalaTheme.Spacing.content)
                .padding(.vertical, 12)
            }
            // A new query starts at the top. A refresh or back navigation
            // keeps the existing scroll position and selected area.
            .id(filter)
            .scrollIndicators(.hidden)
            .refreshable {
                Haptics.medium()
                await model.load(repository: repository)
            }
        }
        .paladalaBackdrop()
        .paladalaTabTitle(.live)
        .navigationDestination(for: LiveRoute.self) { route in
            switch route {
            case .room(let room):
                LivePlayerView(room: room, repository: repository, directory: model)
            }
        }
        .task(id: filter) {
            if !model.didLoad { await model.load(repository: repository) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("直播排序", selection: Binding(
                        get: { model.sort },
                        set: { sort in
                            Haptics.selection()
                            model.select(sort: sort)
                        }
                    )) {
                        Text("熱門優先").tag(LiveSort.popular)
                        Text("最新開播").tag(LiveSort.latest)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.sort == .popular ? "熱門" : "最新")
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                }
                .accessibilityLabel("直播排序")
                .accessibilityValue(model.sort == .popular ? "熱門優先" : "最新開播")
                Button(action: refresh) {
                    if model.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.isLoading)
                .accessibilityLabel("重新整理直播間")
            }
        }
    }

    private func refresh() {
        Haptics.tap()
        Task { await model.load(repository: repository) }
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label(model.errorMessage == nil ? "暫無直播" : "無法載入直播間", systemImage: "play.tv")
        } description: {
            Text(model.errorMessage ?? "稍後再試，或看看其他分區。")
        } actions: {
            Button("重新整理", action: refresh).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    @ViewBuilder
    private var pagination: some View {
        if model.isLoadingMore {
            ProgressView("正在載入更多直播")
        } else if model.hasMore && !model.rooms.isEmpty {
            if let error = model.paginationError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                Haptics.tap()
                Task { await model.loadMore(repository: repository) }
            } label: {
                Label(model.paginationError == nil ? "載入更多直播" : "重試",
                      systemImage: model.paginationError == nil ? "chevron.down" : "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .disabled(model.isLoading)
        }
    }
}

private struct LiveAreaBar: View {
    let areas: [LiveArea]
    let selected: LiveArea?
    let select: (LiveArea?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    tab(nil)
                    ForEach(areas) { area in tab(area) }
                }
                .padding(.horizontal, PaladalaTheme.Spacing.content)
            }
            .onChange(of: selected?.id, initial: true) { _, id in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    proxy.scrollTo(id ?? 0, anchor: .center)
                }
            }
        }
    }

    private func tab(_ area: LiveArea?) -> some View {
        let active = selected?.id == area?.id
        return Button {
            guard !active else { return }
            Haptics.selection()
            select(area)
        } label: {
            Text(area?.name ?? "全部")
                .font(.body.weight(active ? .bold : .medium))
                .fixedSize()
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .overlay(alignment: .bottom) {
                    if active { Capsule().fill(Color.accentColor).frame(width: 22, height: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .id(area?.id ?? 0)
    }
}

/// Shared by the Live tab and the Home live category. An empty grid
/// represents first load; the owning screen handles the empty result.
struct LiveRoomGrid: View {
    let rooms: [BiliLiveRoom]
    var showFeatured = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let wide = horizontalSizeClass == .regular || verticalSizeClass == .compact
        let featureCount = showFeatured && typeSize <= .xLarge ? (wide ? 2 : 1) : 0
        let minimum: CGFloat = typeSize.isAccessibilitySize ? 320 : (wide ? 218 : 152)
        let columns = [GridItem(.adaptive(minimum: minimum), spacing: 12, alignment: .top)]
        VStack(spacing: 18) {
            if featureCount > 0 {
                HStack(spacing: 12) {
                    if rooms.isEmpty {
                        ForEach(0..<featureCount, id: \.self) { _ in placeholderCover }
                    } else {
                        ForEach(rooms.prefix(featureCount)) { room in
                            LiveRoomCard(room: room, featured: true)
                        }
                    }
                }
            }
            LazyVGrid(columns: columns, spacing: 18) {
                if rooms.isEmpty {
                    ForEach(0..<8, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            placeholderCover
                            Capsule().fill(.quaternary).frame(height: 14)
                            Capsule().fill(.quaternary).frame(maxWidth: 100).frame(height: 10)
                        }
                    }
                } else {
                    ForEach(rooms.dropFirst(featureCount)) { room in LiveRoomCard(room: room) }
                }
            }
        }
        .accessibilityElement(children: rooms.isEmpty ? .ignore : .contain)
        .accessibilityLabel("正在載入直播間", isEnabled: rooms.isEmpty)
    }

    private var placeholderCover: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.quaternary)
            .aspectRatio(16 / 9, contentMode: .fit)
    }
}

#Preview("直播載入中") {
    LiveRoomGrid(rooms: [], showFeatured: true).padding().paladalaBackdrop()
}

#Preview("直播列表") {
    let rooms = (1...7).map { id in
        BiliLiveRoom(id: id, title: "山間的清晨，一起看日出", hostName: "小山", areaName: "戶外",
                     coverURL: nil, viewerCount: 125000)
    }
    ScrollView { LiveRoomGrid(rooms: rooms, showFeatured: true).padding() }
        .environmentObject(AppRouter())
        .paladalaBackdrop()
}
