import AVFoundation
import AVKit
import Combine
import ImageIO
import UIKit
import SwiftUI
import Foundation
import Network
import os
import UniformTypeIdentifiers
import XCTest
@testable import Paladala

@MainActor
final class PlaybackAndDesignTests: XCTestCase {
    func testExistingInstallsMigrateToNativeOnce() {
        // The native iOS look is the only shipped design —
        // every stored choice (including previously valid
        // ones) resolves to it.
        XCTAssertEqual(DesignVariant.storedChoice(rawValue: "streetRedesign", migrationVersion: 0), .iosNative)
        XCTAssertEqual(DesignVariant.storedChoice(rawValue: nil, migrationVersion: 0), .iosNative)
        XCTAssertEqual(DesignVariant.storedChoice(rawValue: "expressive", migrationVersion: 1), .iosNative)
        XCTAssertEqual(DesignVariant.userFacingCases, [.iosNative])
    }

    func testGlassPreferenceLevelsAndDefault() {
        XCTAssertEqual(EnvironmentValues().paladalaGlassStyle, .liquid)
        XCTAssertEqual(GlassStyle.allCases.map(\.level), Array(0...4))
        for style in GlassStyle.allCases {
            XCTAssertEqual(GlassStyle(level: style.level), style)
            XCTAssertEqual(GlassStyle(rawValue: style.rawValue), style)
        }
    }

    func testInlinePlayerFollowsMediaAndReservesReadingSpace() {
        let phone = CGSize(width: 390, height: 660)
        func layout(_ aspect: CGFloat) -> VideoDetailLayout {
            VideoDetailLayout(viewport: phone, aspectRatio: aspect, regularWidth: false, displayScale: 2)
        }
        XCTAssertEqual(layout(16.0 / 9).playerHeight, 218.25, accuracy: 0.5)
        XCTAssertEqual(layout(4.0 / 3).playerHeight, 291, accuracy: 0.5)
        XCTAssertEqual(layout(.nan).playerHeight, layout(16.0 / 9).playerHeight)
        let portrait = layout(9.0 / 16)
        XCTAssertGreaterThan(portrait.playerHeight, layout(4.0 / 3).playerHeight)
        XCTAssertGreaterThanOrEqual(phone.height - portrait.playerHeight, 212)
        XCTAssertEqual(portrait.panelWidth, 0)
        XCTAssertEqual(portrait.columnWidth, phone.width)
        let keyboard = VideoDetailLayout(viewport: CGSize(width: 320, height: 310),
                                         aspectRatio: 9.0 / 16, regularWidth: false, displayScale: 2)
        XCTAssertLessThanOrEqual(keyboard.playerHeight, 98)
    }

    func testPhoneAndPortraitPlayerKeepTwoPhysicalPixelsOnEachSide() {
        for scale: CGFloat in [1, 2, 3] {
            for viewport in [CGSize(width: 390, height: 660), CGSize(width: 820, height: 980),
                             CGSize(width: 1024, height: 1300)] {
                let layout = VideoDetailLayout(viewport: viewport, aspectRatio: 16.0 / 9,
                                               regularWidth: viewport.width >= 820, displayScale: scale)
                let edgePixels = (layout.columnWidth - layout.playerWidth) * scale / 2
                XCTAssertEqual(edgePixels, 2, accuracy: 0.001)
                XCTAssertEqual(layout.playerHeight, layout.playerWidth * 9 / 16, accuracy: 0.01)
            }
        }
    }

    func testLandscapeTabletKeepsPlayerMarginsWhenKeyboardOpens() {
        for height: CGFloat in [790, 440] {
            let layout = VideoDetailLayout(viewport: CGSize(width: 1194, height: height),
                                           aspectRatio: 16.0 / 9, regularWidth: true, displayScale: 2)
            XCTAssertEqual(layout.playerInset, 24)
            XCTAssertEqual(layout.playerWidth, layout.columnWidth - 2 * layout.playerInset)
        }
    }

    func testInlinePlayerFitsLandscapeAndResizableTabletWindows() {
        let landscape = VideoDetailLayout(viewport: CGSize(width: 750, height: 265),
                                          aspectRatio: 16.0 / 9, regularWidth: false, displayScale: 2)
        XCTAssertEqual(landscape.playerHeight, 265)
        XCTAssertEqual(landscape.columnWidth + landscape.panelWidth, 750)
        XCTAssertGreaterThanOrEqual(landscape.panelWidth, 300)
        XCTAssertFalse(landscape.showsInfoBelowPlayer)
        let portraitClip = VideoDetailLayout(viewport: CGSize(width: 750, height: 265),
                                             aspectRatio: 9.0 / 16, regularWidth: false, displayScale: 2)
        XCTAssertGreaterThan(portraitClip.panelWidth, landscape.panelWidth)
        XCTAssertGreaterThan(portraitClip.columnWidth, portraitClip.panelWidth)
        let tablet = VideoDetailLayout(viewport: CGSize(width: 1194, height: 740),
                                       aspectRatio: 9.0 / 16, regularWidth: true, displayScale: 2)
        XCTAssertTrue(tablet.showsInfoBelowPlayer)
        XCTAssertEqual(tablet.columnWidth + tablet.panelWidth, 1194)
        XCTAssertGreaterThan(tablet.columnWidth, tablet.panelWidth)
        XCTAssertLessThan(tablet.playerHeight, 740)
        let narrow = VideoDetailLayout(viewport: CGSize(width: 600, height: 780),
                                       aspectRatio: 16.0 / 9, regularWidth: true, displayScale: 2)
        XCTAssertEqual(narrow.panelWidth, 0)
    }

    func testLandscapeTabletBalancesPlayerSidebarAndMargins() {
        for viewport in [CGSize(width: 900, height: 560), CGSize(width: 1080, height: 750),
                         CGSize(width: 1194, height: 790), CGSize(width: 1366, height: 945)] {
            let layout = VideoDetailLayout(viewport: viewport, aspectRatio: 16.0 / 9, regularWidth: true, displayScale: 2)
            XCTAssertTrue(layout.tabletLandscape)
            XCTAssertEqual(layout.playerInset, viewport.width < 1100 ? 18 : 24)
            XCTAssertEqual(layout.columnWidth + layout.panelWidth, viewport.width)
            let thumbnailWidth = layout.panelWidth - layout.playerInset
            XCTAssertEqual(layout.playerWidth + thumbnailWidth + 3 * layout.playerInset, viewport.width)
            XCTAssertGreaterThan(layout.playerWidth, 1.7 * thumbnailWidth)
            XCTAssertGreaterThanOrEqual(thumbnailWidth, 300)
            XCTAssertEqual(layout.playerHeight, layout.playerWidth * 9 / 16, accuracy: 0.5)
            XCTAssertGreaterThanOrEqual(viewport.height - layout.topInset - layout.playerHeight, 180)
        }
        for viewport in [CGSize(width: 810, height: 1080), CGSize(width: 1024, height: 1300),
                         CGSize(width: 1024, height: 440)] {
            let layout = VideoDetailLayout(viewport: viewport, aspectRatio: 16.0 / 9, regularWidth: true, displayScale: 2)
            XCTAssertFalse(layout.tabletLandscape)
            XCTAssertEqual(layout.columnWidth + layout.panelWidth, viewport.width)
        }
    }

    func testVideoSectionsRespectSelectionAcrossSidebarAndKeyboardLayouts() {
        func section(_ selected: VideoDetailSection?, info: Bool, fallback: Bool) -> VideoDetailSection {
            VideoDetailSection.visible(selection: selected, includesInfo: info, preferComments: fallback)
        }
        XCTAssertEqual(section(nil, info: true, fallback: true), .info)
        XCTAssertEqual(section(nil, info: false, fallback: false), .recommendations)
        XCTAssertEqual(section(.info, info: false, fallback: true), .comments)
        XCTAssertEqual(section(nil, info: false, fallback: true), .comments)
        for info in [true, false] {
            XCTAssertEqual(section(.recommendations, info: info, fallback: true), .recommendations)
            XCTAssertEqual(section(.comments, info: info, fallback: false), .comments)
        }
    }

    func testAnUnknownTimelineCannotReportVideoCompletion() {
        XCTAssertFalse(PlayerController.hasReachedEnd(currentTime: 0, duration: 0))
        XCTAssertFalse(PlayerController.hasReachedEnd(currentTime: 0, duration: .nan))
        XCTAssertFalse(PlayerController.hasReachedEnd(currentTime: 1, duration: 60))
        XCTAssertTrue(PlayerController.hasReachedEnd(currentTime: 60, duration: 60))
    }

    func testVideoOnlyPlaybackDoesNotAdvertiseAMissingAudioPlaylist() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        let upstream = try RangeFixtureServer(data: Data(contentsOf: fixture))
        defer { upstream.stop() }
        try await waitUntil { upstream.port != nil }
        let port = try XCTUnwrap(upstream.port)
        let proxy = LocalHLSProxyServer(port: 0)
        defer { proxy.stop() }
        let source = playback(url: URL(string: "http://127.0.0.1:\(port)/video.m4s")!)
        let master = try await proxy.serve(playback: source)
        let (body, response) = try await URLSession.shared.data(from: master)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let playlist = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(playlist.contains("/video.m3u8"))
        XCTAssertFalse(playlist.contains("/audio.m3u8"))
    }

    func testDASHDoesNotBindAnEmptyPlayerItemDuringPreparation() throws {
        let proxy = LocalHLSProxyServer(port: 0)
        let controller = PlayerController(playback: playback(url: URL(string: "http://127.0.0.1:9/video.m4s")!), proxyServer: proxy)
        defer { controller.tearDown(); proxy.stop() }
        XCTAssertEqual(controller.playbackState, .preparing)
        XCTAssertNil(controller.player.currentItem)
        controller.play()
        XCTAssertNil(controller.player.currentItem)
    }

    private func downloadedPlayback(corruptAudio: Bool = false) throws -> BiliPlayback {
        // Match the merged MP4 files that DownloadStore exposes to AVFoundation.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let bundle = Bundle(for: Self.self)
        let video = directory.appendingPathComponent("video.mp4")
        let audio = directory.appendingPathComponent("audio.mp4")
        let videoFixture = try XCTUnwrap(bundle.url(forResource: "playback-video", withExtension: "m4s"))
        try FileManager.default.copyItem(at: videoFixture, to: video)
        if corruptAudio {
            try Data("corrupt audio".utf8).write(to: audio)
        } else {
            let audioFixture = try XCTUnwrap(bundle.url(forResource: "playback-audio", withExtension: "m4s"))
            try FileManager.default.copyItem(at: audioFixture, to: audio)
        }
        var source = playback(url: video, audioURL: audio)
        source.localContext = LocalPlaybackContext(
            directory: directory, mergedVideo: video, mergedAudio: audio
        )
        return source
    }

    func testDownloadedTracksRespectPauseAndSeekDuringPreparationAndRetry() async throws {
        let controller = PlayerController(playback: try downloadedPlayback())
        defer { controller.tearDown() }
        controller.player.isMuted = true
        XCTAssertFalse(controller.usesProxy)
        XCTAssertEqual(controller.playbackState, .preparing)
        XCTAssertNil(controller.player.currentItem)
        controller.pause()
        controller.seek(to: 1.5)
        func seekFinished() -> Bool {
            controller.player.currentItem?.status == .readyToPlay &&
                controller.pendingUserSeek == nil && !controller.isSeeking
        }
        try await waitUntil { seekFinished() || controller.playerError != nil }
        XCTAssertNil(controller.playerError)
        let item = try XCTUnwrap(controller.player.currentItem)
        XCTAssertTrue(item.asset is AVComposition)
        XCTAssertTrue(item.tracks.contains { $0.assetTrack?.mediaType == .audio })
        // The audio fixture has 21 ms of padding beyond the four-second video.
        XCTAssertEqual(item.duration.seconds, 4, accuracy: 0.001)
        XCTAssertEqual(controller.player.rate, 0)
        XCTAssertEqual(controller.currentTime, 1.5, accuracy: 0.05)

        controller.retryPlayback()
        controller.pause()
        XCTAssertNil(controller.player.currentItem)
        try await waitUntil { seekFinished() || controller.playerError != nil }
        XCTAssertNil(controller.playerError)
        XCTAssertFalse(controller.player.currentItem === item)
        XCTAssertEqual(controller.player.currentTime().seconds, 1.5, accuracy: 0.05)
        XCTAssertEqual(controller.player.rate, 0)
        controller.play()
        try await waitUntil { controller.player.currentTime().seconds > 1.8 }
    }

    func testDownloadedVideoSurvivesUnreadableAudio() async throws {
        let controller = PlayerController(playback: try downloadedPlayback(corruptAudio: true))
        defer { controller.tearDown() }
        controller.pause()
        try await waitUntil { controller.player.currentItem?.status == .readyToPlay || controller.playerError != nil }
        XCTAssertNil(controller.playerError)
        let item = try XCTUnwrap(controller.player.currentItem)
        XCTAssertEqual(item.duration.seconds, 4, accuracy: 0.001)
        XCTAssertTrue(item.tracks.contains { $0.assetTrack?.mediaType == .video })
        XCTAssertFalse(item.tracks.contains { $0.assetTrack?.mediaType == .audio })
    }

    func testPositionPublishesOncePerSecondAndNeverRefreshesAppCommands() {
        let proxy = LocalHLSProxyServer(port: 0)
        let controller = PlayerController(
            playback: playback(url: URL(string: "http://127.0.0.1:9/video.m4s")!), proxyServer: proxy
        )
        let store = MiniPlayerStore()
        store.registerExternalController(controller)
        defer {
            store.unregisterExternalController(controller)
            controller.tearDown()
            proxy.stop()
        }

        var positions: [Double] = []
        var commandChanges = 0
        let positionObserver = controller.$currentTime.dropFirst().sink { positions.append($0) }
        let commandObserver = store.objectWillChange.sink { commandChanges += 1 }
        defer {
            positionObserver.cancel()
            commandObserver.cancel()
        }

        for tick in 1...20 { controller.publishPosition(Double(tick) / 2) }
        XCTAssertEqual(positions, (1...10).map(Double.init))
        XCTAssertFalse(controller.publishPosition(.nan, exact: true))
        XCTAssertFalse(controller.publishPosition(-1, exact: true))
        XCTAssertTrue(controller.publishPosition(10.25, exact: true))
        XCTAssertFalse(controller.publishPosition(10.25, exact: true))
        XCTAssertTrue(controller.publishPosition(2.5))
        XCTAssertEqual(positions.suffix(2), [10.25, 2.5])
        XCTAssertEqual(commandChanges, 0)

        controller.setPiPActive(true)
        store.detachInline()
        XCTAssertTrue(store.hasVisiblePlayerSurface)
        controller.setPiPActive(false)
        XCTAssertFalse(store.hasVisiblePlayerSurface)
        XCTAssertEqual(commandChanges, 3)
    }

    private func fixtureVideo(cid: Int) -> BiliVideo {
        BiliVideo(bvid: "BVPlaybackFixture", aid: 0, cid: cid, title: "Playback fixture",
                  ownerName: "Test", coverURL: nil, duration: 4, viewCount: 0,
                  danmakuCount: 0, likeCount: 0, description: "", ownerMid: 0)
    }

    func testRebindingRetainsTheSamePartAndNeverRestoresAcrossParts() throws {
        let source = playback(url: URL(string: "http://127.0.0.1:9/first.m4s")!)
        let changed = playback(url: URL(string: "http://127.0.0.1:9/second.m4s")!)
        let repository = PaladalaRepository(apiClient: BilibiliAPIClient())
        let store = MiniPlayerStore()
        defer { store.controller?.tearDown() }
        let initialOwner = UUID(), newOwner = UUID()
        let video = fixtureVideo(cid: 101)
        store.bind(video: video, playback: source, repository: repository, owner: initialOwner, preferredRate: 1)
        let original = try XCTUnwrap(store.controller)
        original.seek(to: 1.75)
        original.pause()
        XCTAssertEqual(store.continuingPlayback(for: video), source)
        store.bind(video: video, playback: source, repository: repository, owner: newOwner, preferredRate: 1)
        store.detachInline(owner: initialOwner)
        XCTAssertTrue(store.hasVisiblePlayerSurface)
        XCTAssertTrue(store.controller === original)
        XCTAssertFalse(original.transportIsActive)
        XCTAssertEqual(original.pendingUserSeek, 1.75)

        store.bind(video: video, playback: changed, repository: repository, owner: newOwner, preferredRate: 1)
        XCTAssertFalse(store.controller === original)
        XCTAssertEqual(store.controller?.pendingUserSeek, 1.75)
        XCTAssertEqual(store.controller?.transportIsActive, false)
        let otherPart = fixtureVideo(cid: 102)
        XCTAssertNil(store.continuingPlayback(for: otherPart))
        store.bind(video: otherPart, playback: changed, repository: repository, owner: newOwner, preferredRate: 1)
        XCTAssertNil(store.controller?.pendingUserSeek)
        XCTAssertEqual(store.controller?.transportIsActive, true)
    }

    func testFailedPreparationRetriesOnceAndManualRetryRestartsPreparation() async throws {
        let corrupt = try RangeFixtureServer(data: Data(repeating: 0, count: 2_048))
        defer { corrupt.stop() }
        try await waitUntil { corrupt.port != nil }
        let port = try XCTUnwrap(corrupt.port)
        let proxy = LocalHLSProxyServer(port: 0)
        let controller = PlayerController(playback: playback(url: URL(string: "http://127.0.0.1:\(port)/bad.m4s")!), proxyServer: proxy)
        defer { controller.tearDown(); proxy.stop() }
        var attempts = 0
        let observer = controller.$playbackState.sink { if $0 == .preparing { attempts += 1 } }
        defer { observer.cancel() }
        try await waitUntil { controller.playerError != nil && !controller.isRecovering }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(controller.playerError?.recoveryAction, .retryPlayback)
        controller.retryPlayback()
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(controller.playbackState, .preparing)
        XCTAssertNil(controller.playerError)
    }

    func testNonzeroDASHFragmentIsAnIndependentResource() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        let bytes = try Data(contentsOf: fixture)
        let upstream = try RangeFixtureServer(data: bytes)
        defer { upstream.stop() }
        try await waitUntil { upstream.port != nil }
        let port = try XCTUnwrap(upstream.port)
        let proxy = LocalHLSProxyServer(port: 0)
        defer { proxy.stop() }
        let source = playback(url: URL(string: "http://127.0.0.1:\(port)/video.m4s")!)
        let master = try await proxy.serve(playback: source)
        let playlist = master.deletingLastPathComponent().appendingPathComponent("video.m3u8")
        let (data, _) = try await URLSession.shared.data(from: playlist)
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        let path = try XCTUnwrap(lines.first { $0.contains("/segment?") && $0.contains("n=2") })
        let segment = try XCTUnwrap(URL(string: String(path), relativeTo: playlist))
        let (body, response) = try await URLSession.shared.data(from: segment)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertNil(http.value(forHTTPHeaderField: "Content-Range"))
        XCTAssertEqual(body, bytes.subdata(in: 34_364..<52_974))
    }

    func testColdVideoDetailPushAtIPadPortraitWidth() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineDetailProtocol.self]
        // The layout callback can precede the offline comments request.
        // Let the client own the session until the detail task finishes.
        let repository = PaladalaRepository(apiClient: BilibiliAPIClient(session: URLSession(configuration: config)))
        let router = AppRouter()
        let store = MiniPlayerStore()
        // The offline metadata request halts loading before AVPlayer starts.
        let video = fixtureVideo(cid: 0)
        let viewport = CGSize(width: 810, height: 1080)
        var feedAppeared = false
        var detailSize: CGSize?
        let content = ColdVideoDetailNavigation(
            router: router, repository: repository, video: video, viewport: viewport,
            onFeedAppear: { feedAppeared = true }, onDetailLayout: { detailSize = $0 }
        )
        .environmentObject(router)
        .environmentObject(AuthStore())
        .environmentObject(store)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        try await waitUntil { feedAppeared }
        XCTAssertNil(detailSize)
        router.homePath.append(video)
        try await waitUntil { detailSize == viewport }
        XCTAssertNil(store.controller)
    }

    func testDetailRotationAndNativeFullscreenKeepPlayingTheSameItem() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        let upstream = try RangeFixtureServer(data: Data(contentsOf: fixture))
        defer { upstream.stop() }
        try await waitUntil { upstream.port != nil }
        let port = try XCTUnwrap(upstream.port)
        let source = playback(url: URL(string: "http://127.0.0.1:\(port)/video.m4s")!)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineDetailProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let repository = PaladalaRepository(apiClient: BilibiliAPIClient(session: session))
        let store = MiniPlayerStore()
        let video = fixtureVideo(cid: 103)
        store.bind(video: video, playback: source, repository: repository, owner: UUID(), preferredRate: 1)
        let controller = try XCTUnwrap(store.controller)
        controller.pause()
        defer {
            controller.tearDown()
            LocalHLSProxyServer.shared.stop()
            PlayProgressStore.shared.clear(bvid: video.bvid)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let router = AppRouter()
        let auth = AuthStore()
        func content(width: CGFloat? = nil, height: CGFloat? = nil) -> some View {
            VideoDetailView(video: video, repository: repository)
                .environmentObject(router).environmentObject(auth).environmentObject(store)
                .frame(width: width, height: height)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        let host = UIHostingController(rootView: content())
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        func surface(_ parent: UIViewController) -> AVPlayerViewController? {
            if let native = parent as? AVPlayerViewController { return native }
            for child in parent.children {
                if let native = surface(child) { return native }
            }
            return nil
        }
        try await waitUntil(seconds: 12) {
            surface(host) != nil && controller.player.currentItem?.status == .readyToPlay
        }
        let native = try XCTUnwrap(surface(host))
        let item = try XCTUnwrap(controller.player.currentItem)
        controller.seek(to: 1.5)
        try await waitUntil { !controller.isSeeking && controller.player.currentTime().seconds >= 1 }
        let position = controller.player.currentTime().seconds
        XCTAssertEqual(controller.player.rate, 0)

        if UIDevice.current.userInterfaceIdiom == .pad {
            // Windowed iPad scenes need not accept an orientation request.
            // Resize the hosted detail across the real split threshold.
            let scale = window.traitCollection.displayScale
            host.rootView = content(width: 820)
            try await waitUntil { abs(native.view.bounds.width - (820 - 4 / scale)) < 0.5 }
            host.rootView = content(width: 1024)
            let split = VideoDetailLayout(viewport: CGSize(width: 1024, height: window.bounds.height),
                                          aspectRatio: 16.0 / 9, regularWidth: true, displayScale: scale)
            XCTAssertGreaterThan(split.panelWidth, 0)
            try await waitUntil { abs(native.view.bounds.width - split.playerWidth) < 0.5 }
            let tablet = VideoDetailLayout(viewport: CGSize(width: 1080, height: 750),
                                           aspectRatio: 16.0 / 9, regularWidth: true, displayScale: scale)
            host.rootView = content(width: 1080, height: 750)
            try await waitUntil { abs(native.view.bounds.width - tablet.playerWidth) < 0.5 }
            let frame = native.view.convert(native.view.bounds, to: host.view)
            let leading = host.view.safeAreaInsets.left
            let leftMargin = frame.minX - leading
            let gapToRecommendations = leading + tablet.columnWidth - frame.maxX
            XCTAssertEqual(leftMargin, tablet.playerInset, accuracy: 0.25)
            XCTAssertEqual(leftMargin, gapToRecommendations, accuracy: 0.25)
            host.rootView = content()
        } else {
            let wasPortrait = window.bounds.height > window.bounds.width
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: wasPortrait ? .landscapeRight : .portrait))
            try await waitUntil { (window.bounds.height > window.bounds.width) != wasPortrait }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: wasPortrait ? .portrait : .landscapeRight))
            try await waitUntil { (window.bounds.height > window.bounds.width) == wasPortrait }
        }
        XCTAssertTrue(surface(host) === native)
        XCTAssertTrue(store.controller === controller)
        XCTAssertTrue(controller.player.currentItem === item)
        XCTAssertEqual(controller.player.rate, 0)
        XCTAssertEqual(controller.player.currentTime().seconds, position, accuracy: 0.1)

        func button(_ id: String, in view: UIView) -> UIControl? {
            if let control = view as? UIControl, control.accessibilityIdentifier == id { return control }
            for child in view.subviews {
                if let match = button(id, in: child) { return match }
            }
            return nil
        }
        // Use the actual AVKit controls so both transition delegates
        // and the SwiftUI disappearance callbacks run in system order.
        for playing in [false, true] {
            try await waitUntil { host.transitionCoordinator == nil }
            let expand = try XCTUnwrap(button("Fullscreen Button", in: native.view))
            if playing {
                controller.play()
                controller.setRate(0.5)
            }
            expand.sendActions(for: .touchUpInside)
            try await waitUntil {
                controller.isNativeFullscreenActive && host.presentedViewController != nil &&
                    host.presentedViewController?.transitionCoordinator == nil
            }
            let presented = try XCTUnwrap(host.presentedViewController)
            let close = try XCTUnwrap(button("Close Button", in: presented.view))
            let beforeExit = controller.player.currentTime().seconds
            close.sendActions(for: .touchUpInside)
            try await waitUntil { !controller.isNativeFullscreenActive && host.presentedViewController == nil }
            XCTAssertTrue(surface(host) === native)
            XCTAssertTrue(store.controller === controller)
            XCTAssertTrue(controller.player.currentItem === item)
            XCTAssertGreaterThanOrEqual(controller.player.currentTime().seconds, beforeExit - 0.1)
            if playing {
                let afterExit = controller.player.currentTime().seconds
                try await waitUntil { controller.player.currentTime().seconds > afterExit + 0.05 }
                XCTAssertEqual(controller.player.rate, 0.5)
            } else {
                XCTAssertEqual(controller.player.rate, 0)
                XCTAssertEqual(controller.player.currentTime().seconds, position, accuracy: 0.1)
            }
        }
    }

    func testVideoOnlyDASHAdvancesToTheEndAndReplays() async throws {
        try await assertDASHPlayback(withAudio: false)
    }

    func testVideoAndAudioDASHAdvancesToTheEndAndReplays() async throws {
        try await assertDASHPlayback(withAudio: true)
    }

    private func assertDASHPlayback(withAudio: Bool) async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-video", withExtension: "m4s"))
        let upstream = try RangeFixtureServer(data: Data(contentsOf: fixture))
        defer { upstream.stop() }
        try await waitUntil { upstream.port != nil }
        let port = try XCTUnwrap(upstream.port)
        var audioUpstream: RangeFixtureServer?
        if withAudio {
            let audioFixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "playback-audio", withExtension: "m4s"))
            audioUpstream = try RangeFixtureServer(data: Data(contentsOf: audioFixture))
            try await waitUntil { audioUpstream?.port != nil }
        }
        defer { audioUpstream?.stop() }
        let audioURL = audioUpstream?.port.flatMap { URL(string: "http://127.0.0.1:\($0)/audio.m4s") }
        let proxy = LocalHLSProxyServer(port: 0)
        let controller = PlayerController(playback: playback(url: URL(string: "http://127.0.0.1:\(port)/video.m4s")!, audioURL: audioURL), proxyServer: proxy)
        defer { controller.tearDown(); proxy.stop() }

        // Silent video needs a real display surface, just like the app's
        // inline AVPlayerViewController; there is no audio render clock.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let surface = AVPlayerViewController()
        surface.player = controller.player
        window.rootViewController = surface
        window.makeKeyAndVisible()
        defer {
            surface.player = nil
            window.isHidden = true
            previousWindow?.makeKey()
        }

        try await waitUntil(seconds: 15) {
            controller.player.currentItem?.status == .readyToPlay || controller.playerError != nil
        }
        XCTAssertNil(controller.playerError)
        let item = try XCTUnwrap(controller.player.currentItem)
        XCTAssertEqual(item.duration.seconds, 4, accuracy: 0.15)
        if withAudio {
            XCTAssertTrue(item.tracks.contains { $0.assetTrack?.mediaType == .audio },
                          "The DASH audio rendition must reach AVPlayer")
        }
        try await waitUntil { controller.player.currentTime().seconds > 0.25 }
        let screenshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = withAudio ? "Playing DASH with audio" : "Playing silent DASH"
        attachment.lifetime = .keepAlways
        add(attachment)
        try await waitUntil(seconds: 8) {
            PlayerController.hasReachedEnd(currentTime: controller.player.currentTime().seconds, duration: item.duration.seconds)
                && controller.player.timeControlStatus == .paused
        }
        controller.play()
        try await waitUntil {
            controller.player.currentTime().seconds < 1 && controller.player.rate > 0
        }
        XCTAssertNil(controller.playerError)
    }

    private func playback(url: URL, audioURL: URL? = nil) -> BiliPlayback {
        RangeFixtureServer.playback(url: url, audioURL: audioURL)
    }

    private func waitUntil(
        seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Playback condition timed out", file: file, line: line)
                throw NSError(domain: "PlaybackFixture", code: 1)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private struct ColdVideoDetailNavigation: View {
    @ObservedObject var router: AppRouter
    let repository: PaladalaRepository
    let video: BiliVideo
    let viewport: CGSize
    let onFeedAppear: () -> Void
    let onDetailLayout: (CGSize) -> Void
    @Namespace private var heroNamespace

    var body: some View {
        NavigationStack(path: $router.homePath) {
            VideoCard(video: video, repository: repository, heroNamespace: heroNamespace) {
                router.homePath.append(video)
            }
            .onAppear(perform: onFeedAppear)
            .navigationDestination(for: BiliVideo.self) { video in
                VideoDetailView(video: video, repository: repository, heroNamespace: heroNamespace)
                    .onGeometryChange(for: CGSize.self, of: \.size, action: onDetailLayout)
                    .frame(width: viewport.width, height: viewport.height)
                    .environment(\.horizontalSizeClass, .regular)
                    .environment(\.verticalSizeClass, .regular)
            }
        }
    }
}

/// All optional detail requests fail offline. The active video must be
/// recoverable without another playurl request or live account access.
private final class OfflineDetailProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertFalse(request.url?.path.contains("playurl") == true)
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// A local byte-range upstream. Exercises real HTTP, SIDX preparation,
/// manifest generation and AVPlayer without depending on Bilibili's CDN.
final class RangeFixtureServer: @unchecked Sendable {
    // Use the default routing policy even if the simulator's app has been
    // set to a manual multi-connection limit. Never modify the user's settings.
    static func automaticProxy() throws -> LocalHLSProxyServer {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DASHFixture.\(UUID())"))
        return LocalHLSProxyServer(port: 0, btrDefaults: defaults)
    }

    static func playback(url: URL, audioURL: URL? = nil, backups: [URL] = []) -> BiliPlayback {
        let video = BiliDashSource.Track(
            baseURL: url, backupURLs: backups, codecs: "avc1.4D400A", bandwidth: 500_000,
            mimeType: "video/mp4", initializationRange: .init(offset: 0, length: 777),
            indexRange: .init(offset: 777, length: 88), mediaStartOffset: 865,
            totalDuration: 4, width: 160, height: 90, qualityId: nil
        )
        let audio = audioURL.map {
            BiliDashSource.Track(baseURL: $0, backupURLs: [], codecs: "mp4a.40.2", bandwidth: 96_000,
                                 mimeType: "audio/mp4", initializationRange: .init(offset: 0, length: 733),
                                 indexRange: .init(offset: 733, length: 52), mediaStartOffset: 785,
                                 totalDuration: 4.021333, width: nil, height: nil, qualityId: nil)
        }
        return BiliPlayback(dash: BiliDashSource(video: video, audio: audio), fallbackURL: nil,
                            referer: URL(string: "https://www.bilibili.com/")!)
    }

    private let listener: NWListener
    private let data: Data
    private let responseDelay: @Sendable (Range<Int>) -> TimeInterval
    private let shouldReject: @Sendable (Range<Int>, String) -> Bool
    private let queue = DispatchQueue(label: "PlaybackFixtureUpstream")
    var port: UInt16? {
        guard listener.state == .ready, let port = listener.port?.rawValue, port > 0 else { return nil }
        return port
    }

    convenience init(data: Data, responseDelay: @escaping @Sendable (Range<Int>) -> TimeInterval = { _ in 0 }) throws {
        try self.init(data: data, responseDelay: responseDelay, shouldReject: { _, _ in false })
    }

    init(data: Data, responseDelay: @escaping @Sendable (Range<Int>) -> TimeInterval,
         shouldReject: @escaping @Sendable (Range<Int>, String) -> Bool) throws {
        self.shouldReject = shouldReject
        self.data = data
        self.responseDelay = responseDelay
        self.listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, buffered: Data())
        }
        listener.start(queue: queue)
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] bytes, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var request = buffered
            if let bytes { request.append(bytes) }
            guard let text = String(data: request, encoding: .utf8), text.contains("\r\n\r\n") else {
                if complete { connection.cancel() } else { self.receive(connection, buffered: request) }
                return
            }
            let range = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("range:") }
            let values = range?.components(separatedBy: "bytes=").last?.split(separator: "-", omittingEmptySubsequences: false)
            let start = values?.first.flatMap { Int($0) } ?? 0
            let end = min(values?.last.flatMap { Int($0) } ?? (self.data.count - 1), self.data.count - 1)
            guard start >= 0, start <= end else { connection.cancel(); return }
            if self.shouldReject(start..<(end + 1), text) {
                let denied = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: denied, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let body = self.data.subdata(in: start..<(end + 1))
            let status = range == nil ? "200 OK" : "206 Partial Content"
            var headers = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nContent-Length: \(body.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
            if range != nil { headers += "Content-Range: bytes \(start)-\(end)/\(self.data.count)\r\n" }
            var response = Data((headers + "\r\n").utf8)
            response.append(body)
            let payload = response
            self.queue.asyncAfter(deadline: .now() + self.responseDelay(start..<(end + 1))) {
                connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}

@MainActor
final class CoverImagePipelineTests: XCTestCase {
    func testCoverCacheUsesURLAndNormalizedPixelSize() async throws {
        let log = CoverFetchLog()
        let pipeline = CoverImagePipeline { request in
            _ = await log.record(request)
            return UIImage()
        }
        let url = URL(string: "https://example.invalid/cover")!
        let small = CoverImagePipeline.Request(url: url, maximumPixelSize: 96)
        let clamped = CoverImagePipeline.Request(url: url, maximumPixelSize: 48)
        let large = CoverImagePipeline.Request(url: url, maximumPixelSize: 720)
        let other = CoverImagePipeline.Request(url: url.appendingPathComponent("other"), maximumPixelSize: 96)

        XCTAssertNil(pipeline.cachedImage(for: small))
        let smallImage = try await pipeline.image(for: small)
        XCTAssertTrue(pipeline.cachedImage(for: clamped) === smallImage)
        let cached = try await pipeline.image(for: clamped)
        let largeImage = try await pipeline.image(for: large)
        let otherImage = try await pipeline.image(for: other)
        let requests = await log.requests

        XCTAssertTrue(smallImage === cached)
        XCTAssertFalse(smallImage === largeImage)
        XCTAssertFalse(smallImage === otherImage)
        XCTAssertEqual(requests, [small, large, other])
    }

    func testFeedCoverCacheBucketsNearbyFramesAndSharesFullSizeCovers() async throws {
        let log = CoverFetchLog()
        let pipeline = CoverImagePipeline { request in
            _ = await log.record(request)
            return UIImage()
        }
        let url = URL(string: "https://example.invalid/cover")!

        func request(width: CGFloat, scale: CGFloat = 2) -> CoverImagePipeline.Request {
            let fillSize = CoverImagePipeline.FillSize(
                points: CGSize(width: width, height: width * 10 / 16),
                scale: scale
            )
            return CoverImagePipeline.Request(url: url, maximumPixelSize: 720, fillSize: fillSize)
        }

        let small = request(width: 188)
        let nearby = request(width: 189)
        let retina = request(width: 188, scale: 3)
        let wide = request(width: 400)
        let full = CoverImagePipeline.Request(url: url, maximumPixelSize: 720)
        let smallImage = try await pipeline.image(for: small)
        let nearbyImage = try await pipeline.image(for: nearby)
        let retinaImage = try await pipeline.image(for: retina)
        let wideImage = try await pipeline.image(for: wide)
        let fullImage = try await pipeline.image(for: full)
        let requests = await log.requests

        XCTAssertTrue(smallImage === nearbyImage)
        XCTAssertFalse(smallImage === retinaImage)
        XCTAssertTrue(wideImage === fullImage)
        XCTAssertEqual(requests, [small, retina, full])
    }

    func testFeedThumbnailURLOnlyTransformsUnsignedArchiveJPEGs() throws {
        let fillSize = try XCTUnwrap(CoverImagePipeline.FillSize(
            points: CGSize(width: 188, height: 117), scale: 2
        ))
        for host in ["i0.hdslb.com", "i1.hdslb.com", "i2.hdslb.com"] {
            let url = try XCTUnwrap(URL(string: "https://\(host)/bfs/archive/cover.jpg"))
            let request = CoverImagePipeline.Request(url: url, maximumPixelSize: 720, fillSize: fillSize)
            XCTAssertEqual(request.feedThumbnailURL?.absoluteString, "\(url.absoluteString)@416w_260h_1c.jpg")
            XCTAssertNil(CoverImagePipeline.Request(url: url, maximumPixelSize: 720).feedThumbnailURL)
            XCTAssertNil(CoverImagePipeline.Request(url: url, maximumPixelSize: 415, fillSize: fillSize).feedThumbnailURL)
        }

        let excluded = [
            "http://i0.hdslb.com/bfs/archive/cover.jpg",
            "https://i3.hdslb.com/bfs/archive/cover.jpg",
            "https://i0.hdslb.com.invalid/bfs/archive/cover.jpg",
            "https://i0.hdslb.com:444/bfs/archive/cover.jpg",
            "https://i0.hdslb.com/bfs/avatar/cover.jpg",
            "https://i0.hdslb.com/bfs/archive-other/cover.jpg",
            "https://i0.hdslb.com/bfs/archive/cover.png",
            "https://i0.hdslb.com/bfs/archive/cover.jpg?sign=fixture",
            "https://i0.hdslb.com/bfs/archive/cover.jpg#fragment",
            "https://i0.hdslb.com/bfs/archive/cover.jpg@480w_300h_1c.jpg"
        ]
        for value in excluded {
            let url = try XCTUnwrap(URL(string: value))
            let request = CoverImagePipeline.Request(url: url, maximumPixelSize: 720, fillSize: fillSize)
            XCTAssertNil(request.feedThumbnailURL, value)
        }
    }

    func testFeedCoverFallsBackOnlyWhenTheThumbnailIsRejectedOrUndecodable() async throws {
        let fixture = try coverJPEG(orientation: 1)
        let invalidImage = Data("invalid image".utf8)
        let decoder = CoverImageDecoder(maximumConcurrentDecodes: 1)

        for (status, data, expectsFallback) in [(403, fixture, true), (200, invalidImage, true), (200, fixture, false)] {
            let request = try thumbnailRequest()
            let thumbnail = try XCTUnwrap(request.feedThumbnailURL)
            let urls = [thumbnail, request.url]
            let observed = OSAllocatedUnfairLock(initialState: [URL]())
            let session = CoverThumbnailProtocol.makeSession(for: urls) { stub, url in
                observed.withLock { $0.append(url) }
                stub.respond(status: url == thumbnail ? status : 200, data: url == thumbnail ? data : fixture)
            }
            defer {
                session.invalidateAndCancel()
                CoverThumbnailProtocol.removeHandlers(for: urls)
            }

            let image = try await CoverImagePipeline.fetchImage(for: request, session: session, decoder: decoder)
            XCTAssertNotNil(image.cgImage)
            XCTAssertEqual(observed.withLock { $0 }, expectsFallback ? urls : [thumbnail])
        }
    }

    func testCancelledFeedThumbnailDoesNotRequestTheOriginal() async throws {
        let request = try thumbnailRequest()
        let thumbnail = try XCTUnwrap(request.feedThumbnailURL)
        let urls = [thumbnail, request.url]
        let started = XCTestExpectation(description: "Thumbnail request started")
        let observed = OSAllocatedUnfairLock(initialState: [URL]())
        let session = CoverThumbnailProtocol.makeSession(for: urls) { stub, url in
            observed.withLock { $0.append(url) }
            if url == thumbnail {
                started.fulfill()
            } else {
                stub.respond(status: 500, data: Data())
            }
        }
        defer {
            session.invalidateAndCancel()
            CoverThumbnailProtocol.removeHandlers(for: urls)
        }
        let decoder = CoverImageDecoder(maximumConcurrentDecodes: 1)
        let task = Task { try await CoverImagePipeline.fetchImage(for: request, session: session, decoder: decoder) }
        defer { task.cancel() }
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(result, .completed)
        guard result == .completed else { return }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("The cancelled thumbnail request returned an image")
        } catch is CancellationError {
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        XCTAssertEqual(observed.withLock { $0 }, [thumbnail])
    }

    private func thumbnailRequest() throws -> CoverImagePipeline.Request {
        let url = try XCTUnwrap(URL(string: "https://i0.hdslb.com/bfs/archive/\(UUID().uuidString).jpg"))
        let fillSize = try XCTUnwrap(CoverImagePipeline.FillSize(
            points: CGSize(width: 188, height: 117), scale: 2
        ))
        return CoverImagePipeline.Request(url: url, maximumPixelSize: 720, fillSize: fillSize)
    }

    func testFeedCoverDecodesEnoughPixelsForLandscapeAndEXIFRotatedCrops() throws {
        let url = URL(string: "https://example.invalid/cover")!
        let fillSize = try XCTUnwrap(CoverImagePipeline.FillSize(
            points: CGSize(width: 188, height: 117),
            scale: 2
        ))
        let request = CoverImagePipeline.Request(url: url, maximumPixelSize: 720, fillSize: fillSize)
        let fullRequest = CoverImagePipeline.Request(url: url, maximumPixelSize: 720)
        let landscape = try coverJPEG(orientation: 1)
        let portrait = try coverJPEG(orientation: 6)
        let landscapeImage = try XCTUnwrap(CoverImagePipeline.downsample(data: landscape, for: request)?.cgImage)
        let fullImage = try XCTUnwrap(CoverImagePipeline.downsample(data: landscape, for: fullRequest)?.cgImage)
        let portraitImage = try XCTUnwrap(CoverImagePipeline.downsample(data: portrait, for: request)?.cgImage)

        XCTAssertGreaterThanOrEqual(landscapeImage.width, fillSize.width)
        XCTAssertGreaterThanOrEqual(landscapeImage.height, fillSize.height)
        XCTAssertLessThan(landscapeImage.bytesPerRow * landscapeImage.height, fullImage.bytesPerRow * fullImage.height)
        XCTAssertGreaterThanOrEqual(portraitImage.width, fillSize.width)
        XCTAssertGreaterThan(portraitImage.height, portraitImage.width)
        XCTAssertLessThan(portraitImage.height, fullImage.width)
    }

    private func coverJPEG(orientation: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 1_440, height: 810)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(
            destination,
            try XCTUnwrap(image.cgImage),
            [kCGImagePropertyOrientation: orientation] as CFDictionary
        )
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testLastWaiterCancellationStopsTheFetchAndAllowsARetry() async throws {
        let log = CoverFetchLog()
        let fetchStarted = XCTestExpectation(description: "First cover fetch started")
        let fetchCancelled = XCTestExpectation(description: "First cover fetch cancelled")
        let pipeline = CoverImagePipeline { request in
            if await log.record(request) == 1 {
                fetchStarted.fulfill()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    fetchCancelled.fulfill()
                    throw error
                }
            }
            return UIImage()
        }
        let request = CoverImagePipeline.Request(
            url: URL(string: "https://example.invalid/cover")!,
            maximumPixelSize: 720
        )

        let first = Task { try await pipeline.image(for: request) }
        defer { first.cancel() }
        let started = await XCTWaiter.fulfillment(of: [fetchStarted], timeout: 5)
        XCTAssertEqual(started, .completed)
        guard started == .completed else { return }

        first.cancel()
        let stopped = await XCTWaiter.fulfillment(of: [fetchCancelled], timeout: 5)
        XCTAssertEqual(stopped, .completed)
        guard stopped == .completed else { return }
        do {
            _ = try await first.value
            XCTFail("The original waiter received an image after cancellation")
        } catch is CancellationError {
            // The replacement request should start a new fetch.
        }

        let replacement = try await pipeline.image(for: request)
        let cached = try await pipeline.image(for: request)
        let requests = await log.requests
        XCTAssertTrue(replacement === cached)
        XCTAssertEqual(requests, [request, request])
    }

    func testCoverDecoderBoundsConcurrentImageIOWork() async throws {
        let counts = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, total: 0))
        let decoder = CoverImageDecoder(maximumConcurrentDecodes: 2) { _, _ in
            counts.withLock {
                $0.active += 1
                $0.peak = max($0.peak, $0.active)
                $0.total += 1
            }
            Thread.sleep(forTimeInterval: 0.02)
            counts.withLock { $0.active -= 1 }
            return UIImage()
        }
        let request = CoverImagePipeline.Request(
            url: URL(string: "https://example.invalid/cover")!,
            maximumPixelSize: 720
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await decoder.image(data: Data(), for: request) }
            }
            try await group.waitForAll()
        }

        let result = counts.withLock { $0 }
        XCTAssertEqual(result.total, 8)
        XCTAssertEqual(result.active, 0)
        XCTAssertLessThanOrEqual(result.peak, 2)
    }

    func testCoverDecoderSkipsCancelledWorkAndStillReportsInvalidData() async throws {
        let firstStarted = XCTestExpectation(description: "First decode started")
        let nextSubmitted = XCTestExpectation(description: "Next decode submitted")
        let nextFinished = XCTestExpectation(description: "Cancelled decode finished without waiting for the active one")
        let finishFirst = DispatchSemaphore(value: 0)
        let decodedInputs = OSAllocatedUnfairLock(initialState: [Data]())
        let firstInput = Data([1])
        let cancelledInput = Data([2])
        let invalidInput = Data([3])
        let decoder = CoverImageDecoder(maximumConcurrentDecodes: 1) { data, _ in
            decodedInputs.withLock { $0.append(data) }
            if data == firstInput {
                firstStarted.fulfill()
                _ = finishFirst.wait(timeout: .now() + 5)
            }
            return data == invalidInput ? nil : UIImage()
        }
        let request = CoverImagePipeline.Request(
            url: URL(string: "https://example.invalid/cover")!,
            maximumPixelSize: 720
        )

        let first = Task { try await decoder.image(data: firstInput, for: request) }
        defer { finishFirst.signal() }
        let started = await XCTWaiter.fulfillment(of: [firstStarted], timeout: 5)
        XCTAssertEqual(started, .completed)
        guard started == .completed else { return }
        let queued = Task {
            nextSubmitted.fulfill()
            defer { nextFinished.fulfill() }
            return try await decoder.image(data: cancelledInput, for: request)
        }
        let submitted = await XCTWaiter.fulfillment(of: [nextSubmitted], timeout: 5)
        XCTAssertEqual(submitted, .completed)
        queued.cancel()
        let cancelled = await XCTWaiter.fulfillment(of: [nextFinished], timeout: 2)
        XCTAssertEqual(cancelled, .completed)
        finishFirst.signal()

        _ = try await first.value
        do {
            _ = try await queued.value
            XCTFail("A cancelled cover decode returned an image")
        } catch is CancellationError {}
        do {
            _ = try await decoder.image(data: invalidInput, for: request)
            XCTFail("An invalid cover decode returned an image")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotDecodeContentData)
        }
        XCTAssertEqual(decodedInputs.withLock { $0 }, [firstInput, invalidInput])
    }
}

private final class CoverThumbnailProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (CoverThumbnailProtocol, URL) -> Void
    private static let handlers = OSAllocatedUnfairLock(initialState: [URL: Handler]())

    static func makeSession(for urls: [URL], handler: @escaping Handler) -> URLSession {
        handlers.withLock { handlers in
            for url in urls { handlers[url] = handler }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CoverThumbnailProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func removeHandlers(for urls: [URL]) {
        handlers.withLock { handlers in
            for url in urls { handlers.removeValue(forKey: url) }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let handler = Self.handlers.withLock({ $0[url] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        handler(self, url)
    }

    override func stopLoading() {}

    func respond(status: Int, data: Data) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor CoverFetchLog {
    private(set) var requests: [CoverImagePipeline.Request] = []

    func record(_ request: CoverImagePipeline.Request) -> Int {
        requests.append(request)
        return requests.count
    }
}
