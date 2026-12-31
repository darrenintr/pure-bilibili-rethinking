import Foundation
import XCTest
@testable import Paladala

final class DirectHLSAssetTests: XCTestCase {
    func testPlaylistsUseValidatedByteRangesAndSelectedCDNs() throws {
        let primary = URL(string: "https://primary.example/video.m4s")!
        let backup = URL(string: "https://backup.example/video.m4s?token=a%2Fb%3D&part=1")!
        let audioURL = URL(string: "https://audio.example/audio.m4s?token=c%2Bd")!
        let playback = playback(video: track(primary, backups: [backup]), audio: audio(audioURL))
        let prepared = LocalHLSProxyServer.PreparedPlayback(
            video: preparedTrack(upstreamIndex: 1), audio: preparedTrack()
        )
        let playlists = try makePlaylists(playback: playback, prepared: prepared)
        let master = try playlist("master", in: playlists)
        XCTAssertTrue(master.hasPrefix("#EXTM3U\n"))
        XCTAssertTrue(master.contains("#EXT-X-INDEPENDENT-SEGMENTS\n"))
        XCTAssertTrue(master.contains("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\""))
        XCTAssertTrue(master.contains("URI=\"paladala-hls://manifest/audio.m3u8\""))
        XCTAssertTrue(master.contains("CODECS=\"avc1.640028,mp4a.40.2\",RESOLUTION=1920x1080,AUDIO=\"aac\""))
        XCTAssertTrue(master.contains("\npaladala-hls://manifest/video.m3u8\n"))
        let trickPlay = try XCTUnwrap(master.split(separator: "\n").first {
            $0.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:")
        })
        XCTAssertTrue(trickPlay.contains("CODECS=\"avc1.640028\",RESOLUTION=1920x1080"))
        XCTAssertTrue(trickPlay.contains("URI=\"paladala-hls://manifest/video-iframe.m3u8\""))
        XCTAssertFalse(trickPlay.contains("AUDIO"))

        let video = try playlist("video", in: playlists)
        XCTAssertTrue(video.contains("#EXT-X-TARGETDURATION:3\n"))
        XCTAssertTrue(video.contains("#EXT-X-MAP:URI=\"\(backup.absoluteString)\",BYTERANGE=\"64@16\"\n"))
        XCTAssertTrue(video.contains("#EXTINF:1.250000,\n#EXT-X-BYTERANGE:100@100\n\(backup.absoluteString)\n"))
        XCTAssertTrue(video.contains("#EXTINF:2.010000,\n#EXT-X-BYTERANGE:250@210\n\(backup.absoluteString)\n"))
        XCTAssertTrue(video.hasSuffix("#EXT-X-ENDLIST\n"))
        XCTAssertFalse(video.contains(primary.absoluteString))
        let frames = try playlist("video-iframe", in: playlists)
        XCTAssertTrue(frames.contains("#EXT-X-I-FRAMES-ONLY\n"))
        XCTAssertEqual(frames.replacingOccurrences(of: "#EXT-X-I-FRAMES-ONLY\n", with: ""), video)

        let audio = try playlist("audio", in: playlists)
        XCTAssertTrue(audio.contains("#EXT-X-MAP:URI=\"\(audioURL.absoluteString)\",BYTERANGE=\"64@16\""))
        XCTAssertFalse(audio.contains(backup.absoluteString))
    }

    func testSkippedNonKeyframeExtendsPreviousSpanAndTargetDuration() throws {
        let url = URL(string: "https://cdn.example/video.m4s")!
        let prepared = LocalHLSProxyServer.PreparedPlayback(video: preparedTrack(secondSAP: false), audio: nil)
        let playlists = try makePlaylists(playback: playback(video: track(url)), prepared: prepared)
        let frames = try playlist("video-iframe", in: playlists)
        XCTAssertTrue(frames.contains("#EXT-X-TARGETDURATION:4\n"))
        XCTAssertTrue(frames.contains("#EXTINF:3.260000,\n#EXT-X-BYTERANGE:100@100\n"))
        XCTAssertFalse(frames.contains("250@210"))
        XCTAssertTrue(try playlist("video", in: playlists).contains("250@210"))
    }

    func testMasterPreservesHEVCProfileAndLevel() throws {
        let codec = "hvc1.1.6.L120.90"
        let playback = playback(video: track(URL(string: "https://cdn.example/video.m4s")!, codecs: codec))
        let prepared = LocalHLSProxyServer.PreparedPlayback(video: preparedTrack(), audio: nil)
        let playlists = try makePlaylists(playback: playback, prepared: prepared)
        let master = try playlist("master", in: playlists)
        XCTAssertTrue(master.contains("CODECS=\"\(codec)\""))
    }

    func testVideoOnlyLoopbackDoesNotAdvertiseMissingAudioOrKeyframes() throws {
        let playback = playback(video: track(URL(string: "http://127.0.0.1:9012/video.m4s?a=%22")!))
        let prepared = LocalHLSProxyServer.PreparedPlayback(
            video: preparedTrack(startsWithSAP: false), audio: nil
        )
        let playlists = try makePlaylists(playback: playback, prepared: prepared)
        XCTAssertEqual(playlists.count, 2)
        let master = try playlist("master", in: playlists)
        XCTAssertFalse(master.contains("AUDIO"))
        XCTAssertFalse(master.contains("INDEPENDENT-SEGMENTS"))
        XCTAssertFalse(master.contains("I-FRAME-STREAM-INF"))
        let video = try playlist("video", in: playlists)
        XCTAssertTrue(video.contains("http://127.0.0.1:9012/video.m4s?a=%22"))
        XCTAssertEqual(try DirectHLSAsset(playback: playback, prepared: prepared).asset.url.lastPathComponent,
                       "master.m3u8")
    }

    func testRejectsUnsupportedSourcesAndMissingPreparedAudio() {
        let remote = URL(string: "https://cdn.example/track.m4s")!
        let prepared = LocalHLSProxyServer.PreparedPlayback(video: preparedTrack(), audio: nil)
        let native = BiliPlayback(dash: nil, fallbackURL: remote, referer: remote)
        XCTAssertThrowsError(try makePlaylists(playback: native, prepared: prepared)) {
            guard case DirectHLSAsset.PreparationError.unsupportedPlayback = $0 else {
                return XCTFail("Unexpected error \($0)")
            }
        }

        let dash = playback(video: track(remote), audio: audio(remote))
        XCTAssertThrowsError(try makePlaylists(playback: dash, prepared: prepared)) {
            guard case DirectHLSAsset.PreparationError.missingTrack = $0 else {
                return XCTFail("Unexpected error \($0)")
            }
        }
    }

    func testRejectsRemoteHTTPInvalidMirrorAndManifestInjection() {
        let remote = URL(string: "https://cdn.example/track.m4s")!
        let prepared = LocalHLSProxyServer.PreparedPlayback(video: preparedTrack(), audio: nil)
        let plainHTTP = playback(video: track(URL(string: "http://cdn.example/track.m4s")!))
        XCTAssertThrowsError(try makePlaylists(playback: plainHTTP, prepared: prepared))

        let invalidMirror = LocalHLSProxyServer.PreparedPlayback(
            video: preparedTrack(upstreamIndex: 1), audio: nil
        )
        XCTAssertThrowsError(try makePlaylists(
            playback: playback(video: track(remote)), prepared: invalidMirror
        ))

        let invalidCodecs = track(remote, codecs: "avc1\"\n#EXT-X-ENDLIST")
        XCTAssertThrowsError(try makePlaylists(
            playback: playback(video: invalidCodecs), prepared: prepared
        ))
    }

    func testRejectsOverlappingFragmentsAndInvalidDurations() {
        let remote = URL(string: "https://cdn.example/track.m4s")!
        let playback = playback(video: track(remote))
        for track in [preparedTrack(secondRange: 150..<460), preparedTrack(secondDuration: .infinity)] {
            let prepared = LocalHLSProxyServer.PreparedPlayback(video: track, audio: nil)
            XCTAssertThrowsError(try makePlaylists(playback: playback, prepared: prepared)) {
                guard case DirectHLSAsset.PreparationError.invalidSegmentIndex = $0 else {
                    return XCTFail("Unexpected error \($0)")
                }
            }
        }
    }

    func testAssetURLsAreUniqueAcrossBuilds() async throws {
        let url = URL(string: "https://cdn.example/track.m4s")!
        let playback = playback(video: track(url))
        let prepared = LocalHLSProxyServer.PreparedPlayback(video: preparedTrack(), audio: nil)
        let first = try await DirectHLSAsset.build(playback: playback, prepared: prepared)
        let second = try await DirectHLSAsset.build(playback: playback, prepared: prepared)
        XCTAssertNotEqual(first.asset.url, second.asset.url)
    }

    private func makePlaylists(
        playback: BiliPlayback, prepared: LocalHLSProxyServer.PreparedPlayback
    ) throws -> [URL: Data] {
        try DirectHLSAsset.makePlaylists(
            playback: playback, prepared: prepared, baseURL: URL(string: "paladala-hls://manifest/")!
        )
    }

    private func playlist(_ name: String, in playlists: [URL: Data]) throws -> String {
        let url = URL(string: "paladala-hls://manifest/\(name).m3u8")!
        return String(decoding: try XCTUnwrap(playlists[url]), as: UTF8.self)
    }

    private func playback(video: BiliDashSource.Track, audio: BiliDashSource.Track? = nil) -> BiliPlayback {
        BiliPlayback(dash: BiliDashSource(video: video, audio: audio), fallbackURL: nil,
                     referer: URL(string: "https://www.bilibili.com/video/BV1")!)
    }

    private func track(_ url: URL, backups: [URL] = [], codecs: String = "avc1.640028") -> BiliDashSource.Track {
        .init(baseURL: url, backupURLs: backups, codecs: codecs, bandwidth: 10_000,
              mimeType: "video/mp4", initializationRange: .init(offset: 16, length: 64),
              indexRange: .init(offset: 80, length: 20), mediaStartOffset: 100,
              totalDuration: 3.26, width: 1920, height: 1080, qualityId: 80)
    }

    private func audio(_ url: URL) -> BiliDashSource.Track {
        .init(baseURL: url, backupURLs: [], codecs: "mp4a.40.2", bandwidth: 1_000,
              mimeType: "audio/mp4", initializationRange: .init(offset: 16, length: 64),
              indexRange: .init(offset: 80, length: 20), mediaStartOffset: 100,
              totalDuration: 3.26, width: nil, height: nil, qualityId: 30232)
    }

    private func preparedTrack(
        upstreamIndex: Int = 0, startsWithSAP: Bool = true, secondSAP: Bool = true,
        secondRange: Range<Int64> = 210..<460, secondDuration: Double = 2.01
    ) -> LocalHLSProxyServer.PreparedTrack {
        let fragments = [
            MediaFragment(byteRange: 100..<200, startTime: 0, duration: 1.25,
                          startsWithSAP: startsWithSAP, startPrefixHex: nil),
            MediaFragment(byteRange: secondRange, startTime: 1.25, duration: secondDuration,
                          startsWithSAP: secondSAP, startPrefixHex: nil),
        ]
        let index = TrackSegmentIndex(initializationRange: 16..<80, fragments: fragments, timescale: 1_000,
                                      firstMediaOffset: 100, sidxRange: 80..<100, totalDuration: 3.26)
        return .init(index: index, upstreamIndex: upstreamIndex)
    }
}
