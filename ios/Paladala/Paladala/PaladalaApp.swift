import AVFoundation
import Combine
import SwiftUI
import UIKit

@main
struct PaladalaApp: App {
    @Environment(\.scenePhase) private var scenePhase
    // HomeView alone observes mutations. The initial request survives the
    // transition from the welcome pages to the tab hierarchy.
    @State private var homeModel: HomeViewModel
    @State private var didStartServices = false
    @State private var downloadGrace: DownloadBackgroundGrace?
    @UIApplicationDelegateAdaptor(PaladalaAppDelegate.self) private var appDelegate
    @StateObject private var router: AppRouter
    @StateObject private var authStore: AuthStore
    @StateObject private var repository: PaladalaRepository
    @StateObject private var networkMonitor = NetworkMonitor()
    @StateObject private var miniPlayerStore = MiniPlayerStore()
    @StateObject private var errorCenter = AppErrorCenter.shared
    @AppStorage("paladala.themeMode") private var themeMode: ThemeMode = .system
    @AppStorage("paladala.materialDesign") private var materialDesign: MaterialDesign = .liquidGlass
    @AppStorage("paladala.streetMigrationVersion") private var streetMigrationVersion = 0

    init() {
        let defaults = UserDefaults.standard
        let needsExpressiveMigration = defaults.integer(forKey: "paladala.expressiveMigrationVersion") < 1
        let variant = DesignVariant.storedChoice(
            rawValue: defaults.string(forKey: "paladala.designVariant"),
            migrationVersion: defaults.integer(forKey: "paladala.expressiveMigrationVersion")
        )
        if defaults.string(forKey: "paladala.designVariant") != variant.rawValue {
            defaults.set(variant.rawValue, forKey: "paladala.designVariant")
        }
        if needsExpressiveMigration {
            defaults.set(1, forKey: "paladala.expressiveMigrationVersion")
            ICloudSync.shared.mirror(key: "paladala.designVariant", value: variant.rawValue)
        }
        // PR-fix-2026-07-10: register the BG task handler during
        // the launch window.  Previously this happened in
        // `body.onAppear`, but iOS 26 Beta aborts when
        // `BGTaskScheduler.register` runs after the launch window
        // closes, and also rejects `using: nil` outright.  Doing
        // it here — before any `@StateObject` initialisers fire —
        // keeps the call inside the window.  `wireRepository`
        // is still called from `onAppear` because the repository
        // is not yet constructed at this point.
        FollowNotificationService.shared.registerBackgroundHandler()
        LaunchMetrics.shared.mark(.appInitStart)
        // Audio session activation moved out of `init()` —
        // it now happens lazily inside `PlayerController.init`
        // (gated by a one-shot flag), so a cold start that
        // never opens a video never touches the audio HAL.
        let client = BilibiliAPIClient()
        // Pre-warm WbiSigner keys off the launch critical
        // path.  The first signed API request (typically the
        // home feed) used to pay a synchronous round-trip to
        // `/x/web-interface/nav`; with this fire-and-forget
        // task the keys are usually cached by the time the
        // feed view kicks off its network load.
        Task.detached(priority: .userInitiated) {
            await BilibiliAPIClient.prewarmWbiKeys()
        }
        let repo = PaladalaRepository(apiClient: client)
        let auth = AuthStore()
        let appRouter = AppRouter()
        let feed = HomeViewModel()
        _authStore = StateObject(wrappedValue: auth)
        _router = StateObject(wrappedValue: appRouter)
        _repository = StateObject(wrappedValue: repo)
        _homeModel = State(initialValue: feed)

        // Install live providers before any feed work. Account changes are
        // picked up by the next request without recreating the API client.
        client.cookieProvider = { [weak auth] in auth?.activeAccount?.cookieHeader }
        client.appConfigProvider = { [weak auth] in
            guard let account = auth?.activeAccount else { return nil }
            return BiliAppConfig(
                buvid3: account.buvid3, mid: account.mid,
                csrf: account.csrf, accessKey: account.accessKey
            )
        }
        repo.onSessionExpired { [weak appRouter] in
            _ = AppErrorCenter.shared.record(
                BilibiliAPIError.sessionExpired,
                context: "authentication.sessionExpired"
            )
            appRouter?.openLogin()
        }

        // Queue the feed before SwiftUI mounts the first tab. Keychain work
        // stays out of init and must finish before the first signed request.
        Task { @MainActor in
            auth.bootstrap()
            if auth.isLoggedIn {
                Task { await auth.refreshActiveAccountVip() }
            }
            await feed.bootstrap(repository: repo, accountMid: auth.activeAccount?.mid ?? 0)
        }
        // Log the cold start so the diagnostic report has a
        // clear "the session started here" anchor.  Also start
        // the network monitor now so the first `.session` event
        // ("network.changed type=Wi-Fi") is captured even if the
        // user never opens the log viewer.
        diagLog(.app, "app.launch", details: [
            "marketingVersion":
                Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "?",
            "build":
                Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
                as? String ?? "?"
        ])
        DeviceInfo.shared.startIfNeeded()
        // Boot the Paladala Portal reporter.  No-op when the
        // Settings toggle is off OR the xcconfig secret is
        // missing; `start()` self-guards on both.  Fire-and-
        // forget so the launch critical path is unaffected.
        Task.detached(priority: .utility) {
            await LogReporter.shared.start()
        }
        LaunchMetrics.shared.mark(.appInitComplete)
        // If the user opted in via the `PALADALA_COLD_START_DUMP=1`
        // env var (e.g. in the Xcode scheme for a perf run), write
        // the milestone log to `Application Support/Paladala/cold-start.jsonl`
        // on a background queue. The dump is opt-in so production
        // devices never accumulate the file.
        if ProcessInfo.processInfo.environment["PALADALA_COLD_START_DUMP"] == "1" {
            // PR-C Task 3: background JSONL dump via
            // Task.detached(priority: .utility). The dump is
            // fire-and-forget so we do not hold a handle;
            // it writes to Application Support and exits.
            Task.detached(priority: .utility) {
                LaunchMetrics.shared.dumpColdStartReport()
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(repository: repository, homeModel: homeModel)
                .environmentObject(router)
                .environmentObject(authStore)
                .environmentObject(repository)
                .environmentObject(networkMonitor)
                .environmentObject(miniPlayerStore)
                .environmentObject(errorCenter)
                .appErrorAlerts(errorCenter)
                .font(PaladalaTheme.FontRole.body)
                .preferredColorScheme(themeMode.colorScheme)
                .onAppear {
                    guard !didStartServices else { return }
                    didStartServices = true
                    if streetMigrationVersion < 1 {
                        materialDesign = .liquidGlass
                        streetMigrationVersion = 1
                    }

                    // Anonymous buvid3 capture. `BilibiliAPIClient
                    // .generateMobileBuvid()` falls back to a
                    // hard-coded "Paladala-iOS-Device-Seed" shared
                    // by every install — B 站 server fingerprints
                    // that seed and silently gates comment content
                    // for anonymous users. The official iOS app and
                    // every working third-party client (e.g.
                    // guozhigq/pilipala) fetch a real
                    // `/x/frontend/finger/spi` device fingerprint
                    // on first launch and reuse it across requests.
                    // Do the same here so anonymous reads stop
                    // triggering the per-fingerprint silent gate.
                    // Fire-and-forget so the first render does not
                    // pay the network hop; the next comment fetch
                    // (typically within a few hundred ms) sees the
                    // persisted value via `DeviceInfo
                    // .persistedBuvid3`. Errors are logged so a
                    // regression is diagnosable from the in-app
                    // log export.
                    // Shares the single in-flight SPI fetch with the
                    // API client's 412-retry path (`DeviceInfo
                    // .ensureBuvids`) so a launch burst can't
                    // stampede `/x/frontend/finger/spi`.
                    if DeviceInfo.shared.persistedBuvid3 == nil {
                        Task {
                            await DeviceInfo.shared.ensureBuvids()
                        }
                    }

                    // Loopback is started on demand for fallback, sharing or live playback.
                    Task.detached(priority: .utility) {
                        await CDNManager.shared.ensureProbedOnLaunch()
                    }
                    ICloudSync.shared.bootstrap()
                }
                // Keep every account-scoped subsystem in sync on login,
                // account switch, and sign-out. The API providers above
                // read `activeAccount` dynamically, but the follow cache and
                // background poller store snapshots that must be refreshed.
                .onReceive(authStore.$activeAccount) { newAccount in
                    repository.invalidateFollowingsCache()
                    FollowNotificationService.shared.wireRepository(
                        repository,
                        accountMid: newAccount?.mid ?? 0
                    )
                }
                // Forward cross-view login requests (posted by
                // `PlayerView` when a live 403 surfaces the
                // "重新登录" recovery button) to the AppRouter.
                // Posting through NotificationCenter is the only
                // way to bubble an action out of an `AVPlayer`
                // overlay that doesn't hold the AppRouter
                // EnvironmentObject.
                .onReceive(NotificationCenter.default.publisher(
                    for: .paladalaRequestOpenLogin
                )) { _ in
                    router.openLogin()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, downloadGrace == nil {
                let manager = DownloadManager.shared
                guard manager.stateByBvid.values.contains(where: \.isDownloading) else { return }
                downloadGrace = DownloadBackgroundGrace(states: manager.$stateByBvid)
            } else if phase == .active {
                downloadGrace?.finish()
                downloadGrace = nil
            }
        }
        // **macOS (Catalyst) 播放控制菜單 + 鍵盤快捷鍵** —
        // on the Mac these become real menu-bar items; unmodified
        // keys (space/arrows) only reach the menu when no text
        // field or control consumes them first, so typing in the
        // search box is unaffected.  On iOS the commands are
        // inert (no menu bar) but hardware keyboards gain the
        // same shortcuts.  Everything routes through the active
        // `MiniPlayerStore` controller, so the items disable
        // themselves when nothing is playing.
        .commands {
            CommandMenu("播放控制") {
                // Buffering counts as playing for the toggle:
                // `isPlaying` mirrors timeControlStatus, which is
                // `.waitingToPlayAtSpecifiedRate` during a stall —
                // treating that as "paused" would make the menu
                // item call play() (a no-op) exactly when the user
                // is trying to STOP the pending playback.
                let activePlayback = miniPlayerStore.isPlaybackActive
                // Gate on a visible surface: the controller is
                // retained (paused) after leaving the detail page
                // so a round trip can resume — without this, Play
                // would restart audio with no player on screen.
                let surfaceVisible = miniPlayerStore.hasVisiblePlayerSurface
                Button(activePlayback ? "暫停" : "播放") {
                    guard let c = miniPlayerStore.controller else { return }
                    if activePlayback { c.pause() } else { c.play() }
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible)

                // Seek items require a finite duration: for
                // open-ended live streams a skip either no-ops
                // or parks in pendingUserSeek forever.
                Button("後退 10 秒") {
                    miniPlayerStore.controller?.seek(by: -10)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible || !miniPlayerStore.canSeek)

                Button("前進 10 秒") {
                    miniPlayerStore.controller?.seek(by: 10)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible || !miniPlayerStore.canSeek)

                Divider()

                Button("聲音大") {
                    guard let c = miniPlayerStore.controller else { return }
                    c.setVolume(min(1.0, c.volume + 0.1))
                }
                .keyboardShortcut(.upArrow, modifiers: [])
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible)

                Button("聲音細") {
                    guard let c = miniPlayerStore.controller else { return }
                    c.setVolume(max(0.0, c.volume - 0.1))
                }
                .keyboardShortcut(.downArrow, modifiers: [])
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible)

                Divider()

                Menu("播放速度") {
                    ForEach([0.5, 1.0, 1.5, 2.0, 3.0, 4.0, 5.0], id: \.self) { rate in
                        Button(rate == floor(rate) ? "\(Int(rate))x" : String(format: "%gx", rate)) {
                            UserDefaults.standard.set(rate, forKey: "paladala.playbackRate")
                            miniPlayerStore.controller?.setRate(Float(rate))
                        }
                        .disabled(rate > 2 && miniPlayerStore.controller?.fastForwardUnavailable == true)
                    }
                }
                .disabled(miniPlayerStore.controller == nil || !surfaceVisible)
            }
        }
    }
}

/// One system grant per trip to the background. A failed row can stay in
/// the UI indefinitely, so only actual transfers should keep the grant.
@MainActor
final class DownloadBackgroundGrace {
    private var token: UIBackgroundTaskIdentifier = .invalid
    private var observation: AnyCancellable?
    private let end: (UIBackgroundTaskIdentifier) -> Void

    init(
        states: Published<[String: VideoDownloadState]>.Publisher,
        begin: (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier = {
            UIApplication.shared.beginBackgroundTask(withName: "Downloads", expirationHandler: $0)
        },
        end: @escaping (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) {
        self.end = end
        token = begin { [weak self] in self?.finish() }
        guard token != .invalid else { return }
        observation = states
            .first { !$0.values.contains(where: \.isDownloading) }
            .sink { [weak self] _ in self?.finish() }
    }

    func finish() {
        observation = nil
        guard token != .invalid else { return }
        let finished = token
        token = .invalid
        end(finished)
    }
}

// MARK: - Logger

@MainActor
final class Logger: ObservableObject {
    static let shared = Logger()

    @Published private(set) var logs: [String] = []
    private let maxLogs = 1000

    private init() {}

    // The logger and its formatter share main-actor isolation.
    private let timestampFormatter = ISO8601DateFormatter()

    func log(_ message: String, file: String = #file, line: Int = #line) {
        let fileName = (file as NSString).lastPathComponent
        let timestamp = timestampFormatter.string(from: Date())
        let logEntry = "[\(timestamp)] [\(fileName):\(line)] \(message)"

        // `Logger` is @MainActor; the @Published mutation
        // runs on main.  `bpLog(...)` (the callsite deferred
        // to PR-D) is called from every thread on the planet,
        // including URLSession and AVPlayer background
        // callbacks, so `bpLog` re-enters the main actor via
        // `Task { @MainActor in Logger.shared.log(...) }`.
        // Here inside `log(...)` we are already on the main
        // actor, so the mutation is a direct write.
        if self.logs.isEmpty {
            self.logs.append("[Paladala Session Start]")
        }
        self.logs.append(logEntry)
        if self.logs.count > self.maxLogs {
            self.logs.removeFirst()
        }
        // PR-B D10: previously this `print(logEntry)`
        // fired once per diagLog line — every chunk
        // arrival, every seek, every generation bump,
        // every state transition.  During a long video
        // that's tens of thousands of lines per session
        // and the OSLog buffer rolls them in seconds.
        // Replaced with a no-op (the entry is already in
        // the in-memory `logs` ring buffer for the
        // in-app viewer) so production builds don't
        // pay the per-line stdout cost.  DEBUG builds
        // still emit so the Xcode console shows the
        // live stream during development.
        #if DEBUG
        print(logEntry)
        #endif
    }

    func export() -> URL? {
        let allLogs = logs.joined(separator: "\n")
        if allLogs.isEmpty { return nil }

        let fileName = "Paladala_Logs_\(Int(Date().timeIntervalSince1970)).txt"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

        do {
            try allLogs.write(to: tempURL, atomically: true, encoding: .utf8)
            return tempURL
        } catch {
            // PR-B D10: route the export failure through
            // bpLog so it appears in the in-app log viewer
            // and survives into the next diagnostic dump.
            bpLog("Failed to export logs: \(error.localizedDescription)")
            return nil
        }
    }

    func copyToClipboard() {
        let allLogs = logs.joined(separator: "\n")
        UIPasteboard.general.string = allLogs
    }

    func clear() {
        // `Logger` is @MainActor; `bpLog` already hopped
        // us onto the main actor before calling this.
        self.logs.removeAll()
    }
}

func bpLog(_ message: String, file: String = #file, line: Int = #line) {
    // PR-C Task 5: `Logger` is now @MainActor. `bpLog` is
    // called from every thread (URLSession, AVPlayer, GCD
    // timers, BGTaskScheduler) so we hop to the main actor
    // via a structured-concurrency `Task`. The hop is
    // fire-and-forget; the `bpLog` caller does not await
    // the append, which is the same semantics the previous
    // `Task { @MainActor in ... }` inside `log(...)` had.
    Task { @MainActor in
        Logger.shared.log(message, file: file, line: line)
    }
}

// MARK: - Audio Session

enum PlayerAudioSession {
    /// Configure the shared audio session for video playback. Must be called once
    /// at app launch so the system allocates an appropriate route and so the
    /// player can keep rendering audio after the screen locks or the app moves
    /// to the background (when background-audio capability is added).
    static func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true, options: [])
        } catch {
            // Audio session failures are non-fatal for the UI shell — log and
            // continue. The player will still attempt playback, it just may
            // not produce sound on first run.
            bpLog("failed to activate audio session: \(error)")
        }
    }
}
