import SwiftUI

extension BiliLiveRoom {
    var shareURL: URL { URL(string: "https://live.bilibili.com/\(id)")! }

    // The directory's "online" metric is a popularity score.
    var popularity: String {
        guard viewerCount >= 10_000 else { return String(viewerCount) }
        let large = viewerCount >= 100_000_000
        let value = Double(viewerCount) / (large ? 100_000_000 : 10_000)
        let precision = value >= 100 ? 0 : 1
        return value.formatted(.number.grouping(.never).precision(.fractionLength(0...precision)))
            + (large ? "億" : "萬")
    }

    var liveDescription: String {
        [title, hostName, areaName, "人氣 \(popularity)"].filter { !$0.isEmpty }.joined(separator: "，")
    }
}

struct LiveHostAvatar: View {
    let room: BiliLiveRoom
    let size: CGFloat

    var body: some View {
        ResilientImage(url: room.hostAvatarURL, maximumPixelSize: 144,
                       placeholderInitial: String(room.hostName.prefix(1)))
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}

struct LiveBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform")
            Text("直播中")
        }
        .font(.caption2.bold())
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.red, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("直播中")
    }
}

/// Keep the image request tied to the actual size of the cover, including
/// in the smaller room switcher next to the player.
struct LiveRoomCover: View {
    enum Style { case featured, grid, compact }

    let room: BiliLiveRoom
    let style: Style

    private var featured: Bool { style == .featured }

    var body: some View {
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay { FeedCoverImage(url: room.coverURL) }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: featured ? 0.18 : 0.58),
                        .init(color: .black.opacity(featured ? 0.9 : 0.76), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .overlay(alignment: .bottom) {
                if featured {
                    featuredCaption
                } else {
                    HStack(spacing: 4) {
                        popularity
                        Spacer(minLength: 0)
                        if style == .grid { Text(room.areaName).lineLimit(1) }
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.bottom, 7)
                }
            }
            .overlay(alignment: .top) {
                if featured {
                    HStack {
                        LiveBadge()
                        Spacer()
                        popularity
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                    .padding(12)
                }
            }
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: featured ? 20 : 12, style: .continuous))
    }

    private var popularity: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame.fill")
            Text(room.popularity)
        }
        .fixedSize()
    }

    private var featuredCaption: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                Text(room.title)
                    .font(.title3.bold())
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.4), radius: 3)
                HStack(spacing: 6) {
                    LiveHostAvatar(room: room, size: 24)
                        .overlay { Circle().strokeBorder(.white.opacity(0.65), lineWidth: 1) }
                    Text(room.hostName).fontWeight(.semibold)
                    if !room.areaName.isEmpty {
                        Text("·")
                        Text(room.areaName)
                    }
                }
                .font(.subheadline)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "play.circle.fill")
                .font(.system(size: 38, weight: .medium))
                .symbolRenderingMode(.hierarchical)
        }
        .padding(16)
    }
}

struct LiveRoomCard: View {
    let room: BiliLiveRoom
    var featured = false

    @EnvironmentObject private var router: AppRouter
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button {
            Haptics.tap()
            router.openLive(room)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                LiveRoomCover(room: room, style: featured ? .featured : .grid)
                if !featured {
                    HStack(alignment: .top, spacing: 8) {
                        LiveHostAvatar(room: room, size: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(room.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            Text(room.hostName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        }
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PaladalaPressBounceButtonStyle())
        .accessibilityLabel(room.liveDescription)
        .accessibilityHint("進入直播間")
        .accessibilityIdentifier("live.room.\(room.id)")
        .contextMenu {
            ShareLink(item: room.shareURL, subject: Text(room.title)) {
                Label("分享直播間", systemImage: "square.and.arrow.up")
            }
            if let id = room.hostID, id > 0 {
                Button { router.openUP(mid: id) } label: {
                    Label("主播主頁", systemImage: "person.crop.circle")
                }
            }
        }
    }
}
