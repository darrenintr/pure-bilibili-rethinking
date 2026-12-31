import SwiftUI

extension DynamicPost {
    var caption: String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value == attachedVideo?.title.trimmingCharacters(in: .whitespacesAndNewlines) ? "" : value
    }

    var originalURL: URL? {
        // The decoder synthesizes UUIDs for entries with no upstream ID.
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return URL(string: "https://t.bilibili.com/\(id)")
    }
}

/// Used by the timeline, Home's following feed and a creator's profile.
/// The container owns margins and separators so attachments never need a second card.
struct DynamicPostRow: View {
    static let maxWidth: CGFloat = 640
    let post: DynamicPost
    let repository: PaladalaRepository
    var heroNamespace: Namespace.ID?
    var allowsProfileNavigation = true
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        let caption = post.caption
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
            header
            if !caption.isEmpty {
                DynamicCaption(text: caption)
            }
            if let video = post.attachedVideo {
                DynamicVideoAttachment(video: video, repository: repository, heroNamespace: heroNamespace)
            } else if !post.imageURLs.isEmpty {
                DynamicPhotos(urls: post.imageURLs)
            } else if caption.isEmpty {
                if let url = post.originalURL {
                    Link(destination: url) {
                        Label("在 Bilibili 查看動態", systemImage: "arrow.up.right.square")
                            .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                } else {
                    Text("暫時無法顯示這則動態").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: PaladalaTheme.Spacing.s) {
            if allowsProfileNavigation, let mid = post.authorMid, mid > 0 {
                Button {
                    Haptics.selection()
                    router.openUP(mid: mid)
                } label: {
                    author
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看 UP 主主頁")
            } else {
                author
            }
            Spacer(minLength: 0)
            if let url = post.originalURL {
                Menu {
                    ShareLink(item: url) { Label("分享動態", systemImage: "square.and.arrow.up") }
                    Link(destination: url) { Label("查看原文", systemImage: "safari") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多動態選項")
            }
        }
    }

    private var author: some View {
        HStack(spacing: 10) {
            DynamicAvatar(post: post, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(post.author)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(post.timeLabel)
                    if post.attachedVideo != nil || !post.imageURLs.isEmpty {
                        Text("·")
                        Text(post.attachedVideo != nil ? "影片" : "圖文")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct DynamicAvatar: View {
    let post: DynamicPost
    let size: CGFloat

    var body: some View {
        ResilientImage(url: post.authorAvatarURL, maximumPixelSize: 160,
                       placeholderInitial: String(post.author.prefix(1)))
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}

private struct DynamicCaption: View {
    let text: String
    @State private var expanded = false
    @State private var visibleHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let caption = Text(text)
                .font(.body)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            caption
                .lineLimit(expanded ? nil : 6)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
                .background {
                    // Measure wrapping at the actual width and Dynamic Type size.
                    caption.hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                }
            if expanded || fullHeight > visibleHeight + 1 {
                Button(expanded ? "收起" : "展開全文") { expanded.toggle() }
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 36)
            }
        }
    }
}

private struct DynamicVideoAttachment: View {
    let video: BiliVideo
    let repository: PaladalaRepository
    let heroNamespace: Namespace.ID?
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        Button {
            Analytics.log("card_select", ["bvid": video.id, "duration": video.duration])
            Haptics.tap()
            router.openVideo(video)
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { FeedCoverImage(url: video.coverURL) }
                    .overlay(alignment: .bottom) { metrics }
                    .clipShape(.rect(cornerRadius: 14))
                    .modifier(HeroSourceModifier(videoID: video.id, namespace: heroNamespace))
                Text(video.title)
                    .font(.headline)
                    .lineLimit(3)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PaladalaPressBounceButtonStyle())
        .videoContextMenu(for: video, repository: repository)
        .accessibilityHint("播放影片")
        .onAppear { Analytics.log("card_impression", ["bvid": video.id]) }
    }

    private var metrics: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill")
                if video.viewCount > 0 { Text(video.viewCount.compactCount) }
            }
            .accessibilityLabel(video.viewCount > 0 ? "播放 \(video.viewCount) 次" : "影片")
            if video.danmakuCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "text.bubble")
                    Text(video.danmakuCount.compactCount)
                }
                .accessibilityLabel("\(video.danmakuCount) 則彈幕")
            }
            if video.replyCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left")
                    Text(video.replyCount.compactCount)
                }
                .accessibilityLabel("\(video.replyCount) 則評論")
            }
            Spacer(minLength: 0)
            if video.duration > 0 {
                Text(video.duration.mmss).monospacedDigit()
            }
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .padding(.top, 30)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }
}

private struct DynamicPhotos: View {
    let urls: [URL]
    @State private var selection: PhotoSelection?

    private struct PhotoSelection: Identifiable {
        let id: Int
    }

    // Keep the last line full for five, seven and eight pictures.
    private var rows: [Range<Int>] {
        let count = min(9, urls.count)
        var result: [Range<Int>] = []
        var start = 0
        while start < count {
            let remaining = count - start
            let columns = remaining == 1 ? 1 : remaining.isMultiple(of: 3) ? 3 : 2
            result.append(start..<(start + columns))
            start += columns
        }
        return result
    }

    var body: some View {
        VStack(spacing: 3) {
            ForEach(rows, id: \.lowerBound) { row in
                HStack(spacing: 3) {
                    ForEach(row, id: \.self) { index in
                        thumbnail(index, columns: row.count)
                    }
                }
            }
        }
        .clipShape(.rect(cornerRadius: 14))
        .fullScreenCover(item: $selection) { item in
            DynamicPhotoViewer(urls: urls, selected: item.id)
        }
    }

    private func thumbnail(_ index: Int, columns: Int) -> some View {
        Button {
            selection = PhotoSelection(id: index)
        } label: {
            Color.clear
                .aspectRatio(columns == 3 ? 1 : 4 / 3, contentMode: .fit)
                .overlay { FeedCoverImage(url: urls[index]) }
                .clipped()
                .overlay {
                    if index == 8 && urls.count > 9 {
                        Color.black.opacity(0.45)
                        Text("+\(urls.count - 9)").font(.title2.bold()).foregroundStyle(.white)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("圖片 \(index + 1)，共 \(urls.count) 張")
        .accessibilityHint("全螢幕查看")
    }
}

private struct DynamicPhotoViewer: View {
    let urls: [URL]
    @State var selected: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TabView(selection: $selected) {
                ForEach(urls.indices, id: \.self) { index in
                    ResilientImage(url: urls[index], maximumPixelSize: 1200, contentMode: .fit)
                        .tag(index)
                        .accessibilityLabel("圖片 \(index + 1)")
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("\(selected + 1) / \(urls.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct DynamicPostSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.m) {
            HStack(spacing: 10) {
                Circle().frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().frame(width: 112, height: 14)
                    Capsule().frame(width: 80, height: 10)
                }
            }
            RoundedRectangle(cornerRadius: 14).aspectRatio(16 / 9, contentMode: .fit)
            Capsule().frame(height: 15)
            Capsule().frame(width: 144, height: 15)
        }
        .foregroundStyle(.quaternary)
        .accessibilityHidden(true)
    }
}

#Preview("動態 · 文字") {
    DynamicPostRow(
        post: DynamicPost(id: "123", author: "山野日記", authorAvatarURL: nil,
                          text: "趁天黑前，終於趕上這一場日落。", timeLabel: "12 分鐘前",
                          attachedVideo: nil, authorMid: 1),
        repository: PaladalaRepository(apiClient: BilibiliAPIClient())
    )
    .environmentObject(AppRouter())
    .padding()
}
