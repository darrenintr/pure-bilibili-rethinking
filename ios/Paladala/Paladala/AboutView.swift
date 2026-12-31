//
//  AboutView.swift
//  Paladala
//

import SwiftUI
import UIKit

struct AboutView: View {
    private static let gitHubReleasesURL = URL(string:
        "https://github.com/darrenintr/pure-bilibili-rethinking/releases"
    )

    let version: AppVersionInfo
    @State private var copyConfirmation: UUID?
    @State private var updateState: UpdateState = .idle
    @StateObject private var updateManager = UpdateManager.shared
    @StateObject private var shortcutManager = ShortcutManager.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22

    var body: some View {
        ScrollView {
            PaladalaGlassContainer(materialDesign: .liquidGlass, spacing: 4) {
                VStack(spacing: 20) {
                    header
                    updates
                    buildDetails
                }
            }
            .frame(maxWidth: 540)
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 32)
            .frame(maxWidth: .infinity)
        }
        .background { AboutBackdrop().ignoresSafeArea() }
        .navigationTitle(L10n.about.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $shortcutManager.showInstallPrompt) {
            ShortcutInstallPromptView()
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            AboutAppIcon(paused: shortcutManager.showInstallPrompt)
                .padding(.bottom, 6)
            Text("Paladala")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Text("Pure Bilibili · Native iOS")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            versionBadge.padding(.top, 6)
        }
        .multilineTextAlignment(.center)
    }

    private var versionBadge: some View {
        let marketing = Text("\(L10n.about.version) \(version.marketingVersion)")
        let build = Text("\(L10n.about.build) \(version.buildNumber)")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                marketing
                Text("·").accessibilityHidden(true)
                build
            }
            VStack(spacing: 2) {
                marketing
                build
            }
        }
        .font(.subheadline.weight(.medium).monospacedDigit())
        .textSelection(.enabled)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .paladalaGlassSurface(in: panel)
        .accessibilityElement(children: .combine)
    }

    private var updates: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))

        return VStack(spacing: 12) {
            layout {
                Button {
                    updateState = .checking
                } label: {
                    HStack(spacing: 8) {
                        if updateState == .checking {
                            ProgressView().controlSize(.small)
                            Text(L10n.about.checking)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text(L10n.about.checkForUpdates)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 26)
                }
                .paladalaButton(prominent: true)
                .disabled(updateState == .checking)
                .accessibilityHint(L10n.about.checkSourceHint)
                .accessibilityIdentifier("about.checkForUpdates")

                if let url = Self.gitHubReleasesURL {
                    Link(destination: url) {
                        HStack(spacing: 6) {
                            Text("GitHub")
                            Image(systemName: "arrow.up.right")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 26)
                    }
                    .paladalaButton()
                    .accessibilityLabel(L10n.about.viewOnGitHub)
                }
            }
            .font(.headline)
            .controlSize(.large)

            updateResultCard
        }
        .multilineTextAlignment(.center)
        .task(id: updateState == .checking) {
            guard updateState == .checking else { return }
            let result = await UpdateChecker.check(current: version)
            if !Task.isCancelled { updateState = result }
        }
    }

    private var buildDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.about.buildInfo)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 12)
            VStack(spacing: 0) {
                identityRow("shippingbox", L10n.about.releaseType, version.releaseTypeDisplay)
                Divider()
                identityRow("point.3.connected.trianglepath.dotted", L10n.about.channel, version.channel.nonEmptyOrDash)
                if let commit = version.commitShort {
                    Divider()
                    identityRow("chevron.left.forwardslash.chevron.right", L10n.about.commit, commit)
                }
                Divider()
                identityRow("calendar", L10n.about.buildDate, formatDate(version.buildDate))
                Divider()
                identityRow("app.dashed", L10n.about.bundleId, version.bundleId)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 4)
            .paladalaGlassSurface(in: panel)

            identifierButton
            Text(L10n.about.identifierHint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
        }
    }

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: PaladalaTheme.heroRadius, style: .continuous)
    }

    private func identityRow(_ symbol: String, _ label: String, _ value: String) -> some View {
        let title = HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(Color.accentColor)
                .frame(width: symbolWidth)
                .accessibilityHidden(true)
            Text(label)
        }
        let detail = Text(value)
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                title.fixedSize()
                Spacer(minLength: 10)
                detail.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                title
                detail.padding(.leading, symbolWidth + 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private var identifierButton: some View {
        Button {
            UIPasteboard.general.string = version.identifierDisplay
            Haptics.selection()
            copyConfirmation = UUID()
            AccessibilityNotification.Announcement(L10n.about.identifierCopied).post()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(copyConfirmation == nil ? L10n.about.identifier : L10n.about.identifierCopied)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(version.identifierDisplay)
                        .font(.system(.body, design: .monospaced, weight: .medium))
                }
                Spacer(minLength: 0)
                Image(systemName: copyConfirmation == nil ? "doc.on.doc" : "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .contentShape(panel)
            .paladalaGlassSurface(in: panel, interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.about.copyIdentifier)
        .accessibilityValue(version.identifierDisplay)
        .accessibilityIdentifier("about.copyIdentifier")
        .task(id: copyConfirmation) {
            guard copyConfirmation != nil else { return }
            try? await Task.sleep(for: .milliseconds(1400))
            if !Task.isCancelled { copyConfirmation = nil }
        }
    }

    @ViewBuilder
    private var updateResultCard: some View {
        switch updateState {
        case .idle, .checking:
            EmptyView()
        case .upToDate(let remote):
            Label("\(L10n.about.upToDate) · \(remote)", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
        case .updateAvailable(let remote, let downloadURL):
            updateAvailableRows(remote: remote, downloadURL: downloadURL)
        case .devBuild(let remote, let downloadURL):
            devBuildRows(remote: remote, downloadURL: downloadURL)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
        }
    }

    @ViewBuilder
    private func updateAvailableRows(remote: String, downloadURL: URL?) -> some View {
        Label("\(L10n.about.updateAvailable) · \(remote)", systemImage: "arrow.up.circle.fill")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary)
            .symbolRenderingMode(.multicolor)
        installRows(downloadURL: downloadURL)
    }

    @ViewBuilder
    private func devBuildRows(remote: String?, downloadURL: URL?) -> some View {
        Label(L10n.about.devBuild, systemImage: "hammer.fill")
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary)
        if let remote {
            Text("\(L10n.about.latestVersion) · \(remote)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        installRows(downloadURL: downloadURL)
    }

    @ViewBuilder
    private func installRows(downloadURL: URL?) -> some View {
        if let downloadURL {
            Button {
                Task {
                    await updateManager.installLatestFromStore(downloadURL: downloadURL)
                }
            } label: {
                HStack {
                    if updateManager.installState == .opening {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                    }
                    Text(installButtonLabel)
                }
                .frame(maxWidth: .infinity)
            }
            .paladalaButton(prominent: true)
            .disabled(updateManager.installState == .opening)
        } else {
            Button {
                Task {
                    await updateManager.downloadAndInstallLatest()
                }
            } label: {
                Label(L10n.about.openInAltStore, systemImage: "arrow.down.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .paladalaButton()
            .disabled(updateManager.updateDownloadState == .downloading)
        }

        installStatusMessages
    }

    @ViewBuilder
    private var installStatusMessages: some View {
        switch updateManager.installState {
        case .idle, .opening, .opened:
            EmptyView()
        case .noStoreFound:
            VStack(alignment: .leading, spacing: 4) {
                Label(L10n.about.noStoreDetected, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("已開啟來源頁面。在 AltStore 或 SideStore 重新整理來源後即可安裝。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if case .failed(let error) = updateManager.updateDownloadState {
            if error.contains("快捷指令") {
                Button {
                    shortcutManager.checkAndPromptIfNeeded()
                } label: {
                    Label("設定快捷指令", systemImage: "wrench.and.screwdriver")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    private var installButtonLabel: String {
        switch updateManager.installState {
        case .opening:
            return L10n.about.opening
        case .opened(let path):
            switch path {
            case .altStore:
                return L10n.about.openInAltStore
            case .sideStore:
                return L10n.about.openInSideStore
            case .sourcePage, .none:
                return L10n.about.openInAltStore
            }
        case .noStoreFound, .failed:
            return L10n.about.openInAltStore
        case .idle:
            return L10n.about.openInAltStore
        }
    }

    // MARK: - Helpers

    private func formatDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return f.string(from: date)
    }
}

// MARK: - Artwork

private struct AboutAppIcon: View {
    let paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var tapped = false

    var body: some View {
        if reduceMotion {
            icon().accessibilityHidden(true)
        } else {
            Button {
                Haptics.tap()
                tapped.toggle()
            } label: {
                if visible && scenePhase == .active && !paused {
                    PhaseAnimator([false, true]) { raised in
                        icon(raised: raised)
                            .rotation3DEffect(.degrees(raised ? 8 : 0), axis: (x: 0.5, y: 1, z: 0))
                            .offset(y: raised ? -7 : 0)
                    } animation: { _ in .easeInOut(duration: 2.4) }
                } else {
                    icon()
                }
            }
            .buttonStyle(.plain)
            .phaseAnimator([false, true], trigger: tapped) { content, bounce in
                content
                    .scaleEffect(bounce ? 1.10 : 1)
                    .rotationEffect(.degrees(bounce ? -9 : 0))
            } animation: { bounce in
                bounce ? .easeOut(duration: 0.15) : .spring(duration: 0.5, bounce: 0.45)
            }
            .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }
            .accessibilityLabel(L10n.about.playIcon)
            .accessibilityIdentifier("about.icon")
        }
    }

    private func icon(raised: Bool = false) -> some View {
        // The image set links to the same PNG as the launcher icon.
        Image(.aboutAppIcon)
            .resizable()
            .scaledToFit()
            .frame(width: 112, height: 112)
            .overlay {
                LinearGradient(colors: [.clear, .white.opacity(0.35), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 64, height: 160)
                    .rotationEffect(.degrees(25))
                    .offset(x: raised ? 100 : -100)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
            .shadow(color: .blue.opacity(0.22), radius: 12, y: 6)
            .padding(7)
            .paladalaGlassSurface(
                in: RoundedRectangle(cornerRadius: 32, style: .continuous),
                interactive: !reduceMotion
            )
    }
}

/// The two curves echo the highlights in the app icon.
private struct AboutBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .top) {
            PaladalaTheme.canvas
            LinearGradient(
                colors: [.blue.opacity(0.26), .cyan.opacity(0.12), .clear],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            GeometryReader { proxy in
                let width = proxy.size.width
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 245))
                    path.addCurve(to: CGPoint(x: width, y: 64),
                                  control1: CGPoint(x: width * 0.4, y: 215),
                                  control2: CGPoint(x: width * 0.6, y: 50))
                    path.addLine(to: CGPoint(x: width, y: 0))
                    path.addLine(to: .zero)
                }
                .fill(LinearGradient(colors: [.indigo.opacity(0.22), .cyan.opacity(0.22)],
                                     startPoint: .leading, endPoint: .trailing))
                .stroke(.white.opacity(scheme == .dark ? 0.14 : 0.65), lineWidth: 1)
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 82))
                    path.addCurve(to: CGPoint(x: width, y: 270),
                                  control1: CGPoint(x: width * 0.5, y: 120),
                                  control2: CGPoint(x: width * 0.63, y: 290))
                    path.addLine(to: CGPoint(x: width, y: 460))
                    path.addLine(to: CGPoint(x: 0, y: 460))
                }
                .fill(LinearGradient(colors: [.cyan.opacity(0.22), .clear],
                                     startPoint: .top, endPoint: .bottom))
                .stroke(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.18 : 0.8), .clear],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .frame(height: 460)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - UpdateState

/// Result of the most recent "检查更新" tap.  Drives the
/// inline message under the button.  All cases except
/// `.idle` and `.checking` carry enough context for the
/// row to render a complete message without a follow-up
/// network call.
enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(remote: String)
    /// Remote `apps.json` reports a newer version than the
    /// local build. `downloadURL` is the unsigned IPA URL
    /// from `versions[0]` — passed to AltStore / SideStore
    /// via the URL-scheme install path. `remote` is the
    /// marketing-version line shown to the user (e.g.
    /// "0.5.2 (3)").
    case updateAvailable(remote: String, downloadURL: URL?)
    /// Local build is a development / sideloaded binary;
    /// no version comparison is made, but we still surface
    /// the latest `apps.json` entry so the tester can grab
    /// the unsigned IPA via AltStore / SideStore.
    case devBuild(remote: String?, downloadURL: URL?)
    case failed(String)
}

// MARK: - UpdateChecker

/// Fetches the project's AltSource manifest from GitHub
/// Pages and reports whether a newer entry exists in
/// `apps[0].versions[0]`.  The same `apps.json` is what
/// AltStore / SideStore read when the user adds the custom
/// source, so this check is the single source of truth for
/// "is there a newer unsigned IPA available?" — there's no
/// reason to also poll the GitHub Releases API.
///
/// Lives in its own type so the call site can stay a
/// `Button { }` inside the SwiftUI view.
enum UpdateChecker {

    private static let altSourceURL = URL(string:
        "https://darrenintr.github.io/pure-bilibili-rethinking/apps.json"
    )

    /// Public entry point.  Async so the view's `Task { }`
    /// can await the result and update the UI on the main
    /// actor.
    static func check(current: AppVersionInfo) async -> UpdateState {
        guard let altSourceURL else { return .failed(L10n.about.updateFailed) }
        var request = URLRequest(url: altSourceURL)
        request.httpMethod = "GET"
        // Use a recognisable UA so the gh-pages side (and
        // any upstream cache) can tell this is Paladala
        // polling itself.
        request.setValue("Paladala-iOS/\(current.marketingVersion)", forHTTPHeaderField: "User-Agent")
        // GitHub Pages serves `apps.json` as
        // `application/json` (or `text/plain` on edge
        // misconfigurations), so accept both.
        request.setValue("application/json, text/plain;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return .failed(L10n.about.updateFailed)
            }
            let manifest = try JSONDecoder().decode(AltSourceManifest.self, from: data)
            // The single-app case is the only one we ship
            // today (Paladala is the only app in its
            // AltSource), but match by bundleIdentifier to
            // be future-proof if we ever add a sibling.
            guard let app = manifest.apps.first(where: {
                $0.bundleIdentifier == current.bundleId
            }) ?? manifest.apps.first,
                  let latest = app.versions.first,
                  let downloadURL = URL(string: latest.downloadURL) else {
                return .failed(L10n.about.updateFailed)
            }

            let remoteDisplay = "\(latest.version) (\(latest.buildVersion))"
            let localFull = "\(current.marketingVersion).\(current.buildNumber)"
            let remoteFull = "\(latest.version).\(latest.buildVersion)"

            // Local dev builds never match a real release
            // line, so skip the "up to date" branch and
            // surface the latest entry as a devBuild so a
            // tester can grab the unsigned IPA via
            // AltStore / SideStore.
            if current.releaseType.isDevelopment {
                return .devBuild(remote: remoteDisplay, downloadURL: downloadURL)
            }
            switch VersionComparator.compare(localFull, remoteFull) {
            case .orderedAscending:
                return .updateAvailable(remote: remoteDisplay, downloadURL: downloadURL)
            case .orderedSame, .orderedDescending:
                return .upToDate(remote: remoteDisplay)
            }
        } catch {
            bpLog("About: update check failed: \(error.localizedDescription)")
            return .failed(L10n.about.updateFailed)
        }
    }

    /// Subset of the AltSource manifest we care about. See
    /// `scripts/generate_apps_json.py` for the field shape
    /// we actually emit; we only decode the bits the check
    /// needs and ignore the rest.
    ///
    /// `internal` (not `private`) so the test target can
    /// round-trip a sample manifest through the same
    /// `JSONDecoder` to guard against silent schema drift.
    struct AltSourceManifest: Decodable {
        let apps: [AltSourceApp]
    }

    struct AltSourceApp: Decodable {
        let bundleIdentifier: String
        let versions: [AltSourceVersion]
    }

    struct AltSourceVersion: Decodable {
        let version: String
        let buildVersion: String
        let downloadURL: String
    }
}

// MARK: - String helpers

private extension String {
    /// Returns the receiver when non-empty, otherwise a
    /// single em-dash.  Used for "—" placeholders so the
    /// About page never renders an empty cell for a
    /// missing Info.plist value.
    var nonEmptyOrDash: String {
        isEmpty ? "—" : self
    }
}
