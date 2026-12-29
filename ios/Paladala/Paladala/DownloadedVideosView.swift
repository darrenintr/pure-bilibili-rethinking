import SwiftUI

/// List of every video the user has downloaded.  Reached
/// from the profile screen's "离线缓存" quick action
/// (`ProfileRoute.downloads` in `AppRouter`).
///
/// Each row shows the cover, title, duration, on-disk size
/// and the date the download completed.  Tap a row to play
/// (offline-capable — the playback path is `BiliPlayback
/// .localContext` → `LocalHLSProxyServer.serveLocal(...)`).
/// Swipe-to-delete removes both the manifest entry and the
/// on-disk bytes.
///
/// The toolbar exposes a single share-log action: when a
/// download is stuck or the list looks empty, the user can
/// one-tap share the diagnostic report (which now includes a
/// downloads section) so the developer has everything
/// needed to debug — manifest state, in-flight
/// `DownloadManager` state, on-disk byte counts, and the
/// tail of the in-memory event log.
struct DownloadedVideosView: View {
    let repository: PaladalaRepository
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var authStore: AuthStore
    @ObservedObject private var store = DownloadStore.shared
    /// Lazily-prepared report URL. We delay building it until
    /// the user taps, because `DiagnosticLogger.export` writes
    /// to the temp directory (which is fine but not free).
    /// Once `shareURL` is non-nil the toolbar shows a
    /// `ShareLink`; if the temp-file write fails we copy the
    /// report to the clipboard instead.
    @State private var shareURL: URL? = nil
    @State private var recommendations: [BiliVideo] = []
    @State private var startingBvids: Set<String> = []

    var body: some View {
        Group {
            if store.records.isEmpty && recommendations.isEmpty {
                emptyState
            } else {
                List {
                    if !recommendations.isEmpty {
                        Section {
                            ForEach(recommendations) { video in
                                HStack(spacing: PaladalaTheme.Spacing.s) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(video.title)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(2)
                                        Text(video.ownerName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 6)
                                    SmartDownloadButton(
                                        videoID: video.id,
                                        isStarting: startingBvids.contains(video.id)
                                    ) {
                                        Haptics.tap()
                                        startSmartDownload(video)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        } header: {
                            HStack {
                                Text("智能推薦下載")
                                Spacer()
                                Button("全部下載") {
                                    Haptics.tap()
                                    for video in recommendations {
                                        startSmartDownload(video)
                                    }
                                }
                                .font(.caption.weight(.semibold))
                            }
                        } footer: {
                            Text("根據你嘅「稍後再看」清單推薦，方便離線觀看")
                                .font(.caption2)
                        }
                    }
                    ForEach(store.records) { record in
                        Button {
                            Haptics.tap()
                            router.openLocalVideo(record)
                        } label: {
                            DownloadedVideoRow(record: record)
                        }
                        .buttonStyle(PaladalaPressBounceButtonStyle())
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Haptics.tap()
                                DownloadStore.shared.remove(bvid: record.bvid)
                            } label: {
                                Label("刪除下載", systemImage: "trash")
                            }
                        }
                    }
                }
                .paladalaListChrome()
            }
        }
        .background(PaladalaTheme.pageBackground)
        .task { await loadRecommendations() }
        .navigationTitle("離線快取")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let shareURL {
                    // Once the URL is prepared, the system
                    // `ShareLink` takes over — gives AirDrop /
                    // Save-to-Files / Mail / Messages for free
                    // without an `UIActivityViewController`
                    // bridge.
                    ShareLink(item: shareURL) {
                        Image(systemName: "square.and.arrow.up.on.square")
                    }
                    .accessibilityLabel("匯出診斷日誌")
                    .accessibilityHint("匯出診斷日誌可傳送給開發者排查下載問題")
                } else {
                    Button {
                        Haptics.tap()
                        shareDiagnosticReport()
                    } label: {
                        Image(systemName: "square.and.arrow.up.on.square")
                    }
                    .accessibilityLabel("匯出診斷日誌")
                    .accessibilityHint("匯出診斷日誌可傳送給開發者排查下載問題")
                }
            }
        }
    }

    /// Shown when the user has never successfully completed a
    /// download.  Calls out the most common reason (a download
    /// got "stuck at 75%") and offers the export-log action
    /// right next to the empty illustration.
    private var emptyState: some View {
        VStack(spacing: PaladalaTheme.Spacing.section) {
            ContentUnavailableView(
                "暫無下載影片",
                systemImage: "arrow.down.circle",
                description: Text("在影片頁點選下載按鈕儲存到本地")
            )
            if let shareURL {
                ShareLink(item: shareURL) {
                    Label("匯出診斷日誌", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(PaladalaGlassButtonStyle(materialDesign: .liquidGlass))
                .accessibilityHint("下載卡住時把日誌發給開發者")
            } else {
                Button {
                    Haptics.tap()
                    shareDiagnosticReport()
                } label: {
                    Label("匯出診斷日誌", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(PaladalaGlassButtonStyle(materialDesign: .liquidGlass))
                .accessibilityHint("下載卡住時把日誌發給開發者")
            }
        }
        .padding(.bottom, PaladalaTheme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Build the diagnostic report (which now includes a
    /// "Downloads" section with manifest + on-disk byte
    /// counts + in-flight state) and store the file URL so
    /// the toolbar / empty-state `ShareLink` can pick it up.
    /// Falls back to clipboard if the temp-file write fails
    /// (rare on iOS but `ShareLink` cannot survive a nil URL).
    private func shareDiagnosticReport() {
        if let url = DiagnosticLogger.shared.export(
            activeAccount: authStore.activeAccount
        ) {
            shareURL = url
        } else {
            UIPasteboard.general.string = DiagnosticLogger.shared.generateReport(
                activeAccount: authStore.activeAccount
            )
        }
    }
}

/// Subscribe at the row so another video's progress cannot refresh the list.
private struct SmartDownloadButton: View {
    let videoID: String
    let isStarting: Bool
    let action: () -> Void
    @State private var state: VideoDownloadState = .notDownloaded

    var body: some View {
        Group {
            switch state {
            case .downloading(let progress):
                ProgressView(value: progress).frame(width: 44)
            case .downloaded:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("已下載")
            case .failed, .notDownloaded:
                Button(action: action) {
                    Image(systemName: isStarting ? "arrow.down.circle.fill" : "arrow.down.circle")
                        .font(.title3)
                }
                .accessibilityLabel("下載影片")
                .buttonStyle(.plain)
                .disabled(isStarting)
            }
        }
        .onReceive(VideoDownloadState.updates(for: videoID)) { next in
            if next != state { state = next }
        }
    }
}

private extension DownloadedVideosView {
    func loadRecommendations() async {
        guard authStore.isLoggedIn else { return }
        guard let videos = try? await repository.watchLaterVideos(), !Task.isCancelled else { return }
        var seen = Set(store.records.map(\.bvid))
        let transfers = DownloadManager.shared.stateByBvid
        recommendations = videos.filter {
            transfers[$0.id]?.isDownloading != true && seen.insert($0.id).inserted
        }
    }

    func startSmartDownload(_ video: BiliVideo) {
        guard DownloadManager.shared.stateByBvid[video.id]?.isDownloading != true,
              store.record(for: video.id) == nil,
              startingBvids.insert(video.id).inserted else { return }
        Task {
            defer { startingBvids.remove(video.id) }
            do {
                let playback = try await repository.playback(for: video)
                DownloadManager.shared.start(video: video, playback: playback)
            } catch {
                diagLog(.download, "smart download playback fetch failed",
                        details: ["bvid": video.id, "error": "\(error)"])
            }
        }
    }
}

struct DownloadedVideoRow: View {
    let record: DownloadRecord

    /// Cached `Date.FormatStyle` for the row's
    /// "downloaded at" timestamp.  The chained
    /// `year()/month()/day()/hour()/minute()` formatters
    /// build a fresh `Date.FormatStyle` spec on every call —
    /// previously paid per cell per scroll frame.
    fileprivate static let downloadedAtFormat: Date.FormatStyle = Date.FormatStyle.dateTime
        .year()
        .month()
        .day()
        .hour()
        .minute()

    var body: some View {
        HStack(alignment: .top, spacing: PaladalaTheme.Spacing.m) {
            ResilientImage(url: record.coverURL, maximumPixelSize: 480)
                .frame(width: 120, height: 68)
                .clipShape(.rect(cornerRadius: PaladalaTheme.Spacing.s))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.xs) {
                Text(record.title)
                    .font(PaladalaTheme.FontRole.cardTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(record.ownerName)
                    .font(PaladalaTheme.FontRole.labelMono)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: PaladalaTheme.Spacing.s) {
                    Label(durationLabel, systemImage: "clock")
                    Label(record.sizeBytes.compactFileSize,
                          systemImage: "internaldrive")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                Text(record.downloadedAt.formatted(DownloadedVideoRow.downloadedAtFormat))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, PaladalaTheme.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// `BiliVideo.duration` is in seconds.  Format as
    /// `mm:ss` (or `h:mm:ss` for clips over an hour).
    private var durationLabel: String {
        let total = record.duration
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private extension Int64 {
    /// Render an on-disk byte count as a compact human
    /// string (`"71.2 MB"`, `"1.4 GB"`).  We deliberately
    /// use the binary (1024-based) units so the number
    /// matches what the user sees in iOS's own storage
    /// settings.
    var compactFileSize: String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useMB, .useGB, .useKB]
        f.countStyle = .file
        return f.string(fromByteCount: self)
    }

    /// One formatter per process.  `ByteCountFormatter` is
    /// expensive to allocate (CFNumberFormatter + locale
    /// resolution) and the row body fires it on every
    /// visible cell during scroll — without caching the
    /// downloads list takes a measurable hit in the
    /// Instruments → Time Profiler trace.  Marked
    /// `nonisolated` so the formatter singleton is
    /// reachable from the cell body without forcing a
    /// MainActor hop (the surrounding `View` body is
    /// already MainActor, but isolating the property
    /// would require an `await` on every cell render).
}
