import AVFoundation
import Foundation

/// Supplies the HLS playlists in memory. AVPlayer fetches the referenced fMP4
/// ranges itself. Retain this object while its asset is bound to the player.
final class DirectHLSAsset: @unchecked Sendable {
    enum PreparationError: Error {
        case unsupportedPlayback
        case missingTrack
        case invalidCDNURL
        case invalidSegmentIndex
        case invalidMetadata
    }

    let asset: AVURLAsset
    private let loader: PlaylistLoader

    init(playback: BiliPlayback, prepared: LocalHLSProxyServer.PreparedPlayback) throws {
        let baseURL = URL(string: "paladala-hls://manifest/\(UUID().uuidString)/")!
        let playlists = try Self.makePlaylists(playback: playback, prepared: prepared, baseURL: baseURL)
        let referer = playback.referer.absoluteString
        guard Self.isSafeURI(referer) else { throw PreparationError.invalidMetadata }

        let loader = PlaylistLoader(playlists: playlists)
        // Match the existing AVURLAsset path for Bilibili's Referer. Whether
        // AVFoundation applies this option to HLS media requests is OS-dependent.
        let asset = AVURLAsset(url: baseURL.appendingPathComponent("master.m3u8"), options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["Referer": referer],
            AVURLAssetHTTPUserAgentKey: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 "
                + "like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/18.0 Mobile/15E148 Safari/604.1",
        ])
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "Paladala.DirectHLSAsset"))
        self.loader = loader
        self.asset = asset
    }

    nonisolated static func build(
        playback: BiliPlayback, prepared: LocalHLSProxyServer.PreparedPlayback
    ) async throws -> DirectHLSAsset {
        try Task.checkCancellation()
        let result = try DirectHLSAsset(playback: playback, prepared: prepared)
        try Task.checkCancellation()
        return result
    }

    static func makePlaylists(
        playback: BiliPlayback, prepared: LocalHLSProxyServer.PreparedPlayback, baseURL: URL
    ) throws -> [URL: Data] {
        guard let dash = playback.dash, playback.localContext == nil else {
            throw PreparationError.unsupportedPlayback
        }
        guard (dash.audio == nil) == (prepared.audio == nil) else {
            throw PreparationError.missingTrack
        }
        let masterURL = baseURL.appendingPathComponent("master.m3u8")
        let videoURL = baseURL.appendingPathComponent("video.m3u8")
        let audioURL = baseURL.appendingPathComponent("audio.m3u8")
        let video = try mediaPlaylist(for: dash.video, prepared: prepared.video)
        var playlists = [videoURL: video.data]
        if let audio = dash.audio, let preparedAudio = prepared.audio {
            playlists[audioURL] = try mediaPlaylist(for: audio, prepared: preparedAudio).data
        }
        let bandwidth = LocalHLSProxyServer.masterPlaylistBandwidthDecision(
            declaredVideoBps: dash.video.bandwidth,
            declaredAudioBps: dash.audio?.bandwidth ?? 0,
            videoFragments: prepared.video.index.fragments,
            audioFragments: prepared.audio?.index.fragments ?? []
        )
        let combinedPeak = Double(bandwidth.videoPeakBps) + Double(bandwidth.audioPeakBps)
        let peakWithMargin = Int((combinedPeak * 1.15).rounded(.up))
        var master = ["#EXTM3U", "#EXT-X-VERSION:7"]
        if prepared.video.index.fragments.allSatisfy(\.startsWithSAP),
           prepared.audio?.index.fragments.allSatisfy(\.startsWithSAP) ?? true {
            master.append("#EXT-X-INDEPENDENT-SEGMENTS")
        }
        var codecs = dash.video.codecs
        if let audio = dash.audio {
            codecs += ",\(audio.codecs)"
            master.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",NAME=\"Default\","
                + "DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioURL.absoluteString)\"")
        }
        var variant = "#EXT-X-STREAM-INF:BANDWIDTH=\(max(1, bandwidth.bandwidth, peakWithMargin))"
            + ",CODECS=\"\(codecs)\""
        if let width = dash.video.width, let height = dash.video.height, width > 0, height > 0 {
            variant += ",RESOLUTION=\(width)x\(height)"
        }
        if dash.audio != nil { variant += ",AUDIO=\"aac\"" }
        master += [variant, videoURL.absoluteString]
        if let frames = DASHIFramePlaylist(index: prepared.video.index) {
            let url = baseURL.appendingPathComponent("video-iframe.m3u8")
            master.append(frames.streamInfo(video: dash.video, peak: bandwidth.videoPeakBps,
                                            uri: url.absoluteString))
            let playlist = frames.mediaPlaylist(map: video.map) { _, range in
                (video.uri, range.lowerBound)
            }
            playlists[url] = Data(playlist.utf8)
        }
        master.append("")
        playlists[masterURL] = Data(master.joined(separator: "\n").utf8)
        return playlists
    }

    private static func mediaPlaylist(
        for track: BiliDashSource.Track, prepared: LocalHLSProxyServer.PreparedTrack
    ) throws -> (data: Data, map: String, uri: String) {
        let candidates = [track.baseURL] + track.backupURLs
        guard candidates.indices.contains(prepared.upstreamIndex) else {
            throw PreparationError.invalidCDNURL
        }
        let url = candidates[prepared.upstreamIndex]
        let uri = url.absoluteString
        guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil, isSafeURI(uri),
              url.scheme?.lowercased() == "https"
                || (url.scheme?.lowercased() == "http" && host == "127.0.0.1") else {
            throw PreparationError.invalidCDNURL
        }
        guard !track.codecs.isEmpty,
              track.codecs.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90)
                  || ($0 >= 97 && $0 <= 122) || $0 == 46 }),
              (0...Int(Int32.max)).contains(track.bandwidth) else {
            throw PreparationError.invalidMetadata
        }

        let index = prepared.index
        let initialization = index.initializationRange
        guard initialization.lowerBound >= 0, !initialization.isEmpty,
              !index.fragments.isEmpty else { throw PreparationError.invalidSegmentIndex }

        var previousEnd = initialization.upperBound
        var maxDuration: Double = 0
        var segments: [String] = []
        let locale = Locale(identifier: "en_US_POSIX")
        for fragment in index.fragments {
            let range = fragment.byteRange
            guard range.lowerBound >= previousEnd, !range.isEmpty,
                  fragment.duration >= 0.000001, fragment.duration <= Double(Int32.max),
                  Double(range.upperBound - range.lowerBound) * 8 / fragment.duration < Double(Int64.max) / 4 else {
                throw PreparationError.invalidSegmentIndex
            }
            previousEnd = range.upperBound
            maxDuration = max(maxDuration, fragment.duration)
            let duration = String(format: "%.6f", locale: locale, fragment.duration)
            segments += ["#EXTINF:\(duration),", "#EXT-X-BYTERANGE:\(hlsByteRange(range))", uri]
        }

        let map = "#EXT-X-MAP:URI=\"\(uri)\",BYTERANGE=\"\(hlsByteRange(initialization))\""
        let lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-PLAYLIST-TYPE:VOD",
                     "#EXT-X-TARGETDURATION:\(Int(maxDuration.rounded(.up)))", "#EXT-X-MEDIA-SEQUENCE:0", map]
            + segments + ["#EXT-X-ENDLIST", ""]
        return (Data(lines.joined(separator: "\n").utf8), map, uri)
    }

    private static func hlsByteRange(_ range: Range<Int64>) -> String {
        "\(range.upperBound - range.lowerBound)@\(range.lowerBound)"
    }

    private static func isSafeURI(_ uri: String) -> Bool {
        uri.utf8.allSatisfy { (33...126).contains($0) && $0 != 34 && $0 != 92 }
    }

    private final class PlaylistLoader: NSObject, AVAssetResourceLoaderDelegate {
        private let playlists: [URL: Data]

        init(playlists: [URL: Data]) {
            self.playlists = playlists
        }

        func resourceLoader(
            _ resourceLoader: AVAssetResourceLoader,
            shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
        ) -> Bool {
            guard let url = request.request.url, let data = playlists[url] else { return false }

            if let info = request.contentInformationRequest {
                let playlistTypes = ["public.m3u-playlist", "com.apple.m3u8-playlist"]
                if let allowed = info.allowedContentTypes, !allowed.isEmpty {
                    guard let contentType = playlistTypes.first(where: allowed.contains) else {
                        request.finishLoading(with: URLError(.cannotDecodeContentData))
                        return true
                    }
                    info.contentType = contentType
                } else {
                    info.contentType = playlistTypes[0]
                }
                info.contentLength = Int64(data.count)
                info.isByteRangeAccessSupported = true
                info.isEntireLengthAvailableOnDemand = true
            }
            if let bytes = request.dataRequest {
                let offset = max(bytes.currentOffset, bytes.requestedOffset)
                guard bytes.requestedOffset >= 0, offset <= Int64(data.count), bytes.requestedLength >= 0 else {
                    request.finishLoading(with: URLError(.cannotDecodeContentData))
                    return true
                }
                let start = Int(offset)
                let available = data.count - start
                let length = bytes.requestsAllDataToEndOfResource ? available
                    : min(available, max(0, bytes.requestedLength - Int(offset - bytes.requestedOffset)))
                if length > 0 {
                    bytes.respond(with: data.subdata(in: start..<(start + length)))
                }
            }
            request.finishLoading()
            return true
        }
    }
}

/// Both DASH transports use the same keyframe timeline. Direct requests use
/// absolute CDN offsets, while the proxy exposes each fragment at offset zero.
struct DASHIFramePlaylist {
    private var entries: [(index: Int, range: Range<Int64>, duration: Double)] = []
    private let targetDuration: Int

    init?(index: TrackSegmentIndex) {
        // Omitting a leading non-SAP fragment would shift the whole timeline.
        guard index.fragments.first?.startsWithSAP == true else { return nil }
        for (i, fragment) in index.fragments.enumerated() {
            if fragment.startsWithSAP {
                entries.append((i, fragment.byteRange, fragment.duration))
            } else {
                // EXTINF spans the time until the next listed keyframe.
                entries[entries.count - 1].duration += fragment.duration
            }
        }
        guard let longest = entries.lazy.map(\.duration).max(),
              longest > 0, longest <= Double(Int32.max) else { return nil }
        targetDuration = Int(longest.rounded(.up))
    }

    func streamInfo(video: BiliDashSource.Track, peak: Int64, uri: String) -> String {
        // AVPlayer fetches whole fragments. Allow the same headroom as
        // the regular variant, even when the clip has a low measured peak.
        let bandwidth = max(1, video.bandwidth, Int((Double(peak) * 1.15).rounded(.up)))
        var line = "#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=\(bandwidth),CODECS=\"\(video.codecs)\""
        if let width = video.width, let height = video.height, width > 0, height > 0 {
            line += ",RESOLUTION=\(width)x\(height)"
        }
        return line + ",URI=\"\(uri)\""
    }

    func mediaPlaylist(
        map: String, location: (Int, Range<Int64>) -> (uri: String, offset: Int64)
    ) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-PLAYLIST-TYPE:VOD",
                     "#EXT-X-TARGETDURATION:\(targetDuration)", "#EXT-X-MEDIA-SEQUENCE:0",
                     "#EXT-X-I-FRAMES-ONLY", map]
        let locale = Locale(identifier: "en_US_POSIX")
        for entry in entries {
            let (uri, offset) = location(entry.index, entry.range)
            let duration = String(format: "%.6f", locale: locale, entry.duration)
            let length = entry.range.upperBound - entry.range.lowerBound
            lines += ["#EXTINF:\(duration),", "#EXT-X-BYTERANGE:\(length)@\(offset)", uri]
        }
        lines += ["#EXT-X-ENDLIST", ""]
        return lines.joined(separator: "\n")
    }
}
