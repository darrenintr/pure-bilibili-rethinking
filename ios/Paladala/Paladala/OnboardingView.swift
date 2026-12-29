import SwiftUI

struct OnboardingView: View {
    let onFinish: () -> Void
    @State private var page: Page = .welcome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private enum Page: Int, CaseIterable {
        case welcome, playback, preferences, account
    }

    private var isCompact: Bool { verticalSizeClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            header
            TabView(selection: $page) {
                ForEach(Page.allCases, id: \.self) { step in
                    ScrollView(.vertical) {
                        pageContent(step)
                            .frame(maxWidth: 480)
                            .padding(.horizontal, PaladalaTheme.Spacing.xl)
                            .padding(.vertical, PaladalaTheme.Spacing.l)
                            .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(.center, for: .alignment)
                    .scrollBounceBehavior(.basedOnSize)
                    .tag(step)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            footer
        }
        .background { OnboardingBackdrop().ignoresSafeArea() }
    }

    private var header: some View {
        HStack {
            Text("paladala")
                .font(.system(.title2, design: .rounded, weight: .bold))
                .accessibilityLabel("Paladala")
            Spacer()
            if page != .account {
                Button {
                    Haptics.tap()
                    onFinish()
                } label: {
                    Text(L10n.onboarding.ctaSkip).frame(minHeight: 30)
                }
                .paladalaButton()
                .accessibilityIdentifier("onboarding.skip")
            }
        }
        .frame(minHeight: 44)
        .frame(maxWidth: 560)
        .padding(.horizontal, PaladalaTheme.Spacing.xl)
        .padding(.top, isCompact ? 0 : PaladalaTheme.Spacing.s)
    }

    @ViewBuilder
    private func pageContent(_ step: Page) -> some View {
        switch step {
        case .welcome:
            feature(symbol: nil, title: L10n.onboarding.page1Title,
                    detail: "瀏覽推薦影片、追蹤 UP 主動態，隨時加入直播。")
        case .playback:
            feature(symbol: "pip.exit", title: "切換 App，繼續看",
                    detail: "開啟畫中畫，回覆訊息時也能在小視窗繼續播放。")
        case .preferences:
            OnboardingPreferences()
        case .account:
            feature(symbol: "person.crop.circle.badge.checkmark", title: "在不同裝置接著看",
                    detail: "到「我的」登入 Bilibili，就能同步觀看記錄、收藏和稍後再看。")
        }
    }

    private func feature(symbol: String?, title: String, detail: String) -> some View {
        VStack(spacing: PaladalaTheme.Spacing.m) {
            OnboardingArtwork(symbol: symbol)
                .frame(maxWidth: isCompact ? 180 : 320)
                .padding(.bottom, isCompact ? 0 : PaladalaTheme.Spacing.xl)
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.body)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .frame(maxWidth: 310)
        }
        .multilineTextAlignment(.center)
    }

    private var footer: some View {
        VStack(spacing: isCompact ? 8 : 24) {
            HStack(spacing: PaladalaTheme.Spacing.s) {
                ForEach(Page.allCases, id: \.self) { step in
                    Capsule()
                        .fill(step == page ? Color.accentColor : Color.secondary.opacity(0.32))
                        .frame(width: step == page ? 22 : 7, height: 7)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("第 \(page.rawValue + 1) 頁，共 \(Page.allCases.count) 頁")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(by: 1)
                case .decrement: move(by: -1)
                @unknown default: break
                }
            }

            PaladalaGlassContainer(materialDesign: .liquidGlass, spacing: 4) {
                HStack(spacing: PaladalaTheme.Spacing.m) {
                    if page != .welcome {
                        Button { move(by: -1) } label: {
                            Image(systemName: "chevron.backward")
                                .font(.headline)
                                .frame(width: 54, height: 54)
                                .paladalaGlassSurface(in: Circle(), interactive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上一頁")
                    }
                    Button {
                        if page == .account {
                            Haptics.tap()
                            onFinish()
                        } else {
                            move(by: 1)
                        }
                    } label: {
                        Text(page == .account ? "開始使用" : "繼續")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .paladalaButton(prominent: true)
                    .controlSize(.large)
                    .accessibilityIdentifier("onboarding.next")
                }
            }
        }
        .frame(maxWidth: 440)
        .padding(.horizontal, PaladalaTheme.Spacing.xxl)
        .padding(.bottom, isCompact ? 4 : PaladalaTheme.Spacing.l)
    }

    private func move(by offset: Int) {
        guard let next = Page(rawValue: page.rawValue + offset) else { return }
        Haptics.selection()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            page = next
        }
    }
}

private struct OnboardingPreferences: View {
    @AppStorage("paladala.danmakuEnabled") private var danmakuEnabled = true
    @AppStorage("paladala.backgroundAudio") private var backgroundAudio = false
    @AppStorage("paladala.iCloudSync") private var iCloudSync = false
    @ObservedObject private var sync = ICloudSync.shared

    var body: some View {
        VStack(spacing: PaladalaTheme.Spacing.xl) {
            VStack(spacing: PaladalaTheme.Spacing.s) {
                Text("選擇你的偏好")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("之後可在「我的」隨時更改")
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            PaladalaGlassContainer(materialDesign: .liquidGlass, spacing: 4) {
                VStack(spacing: PaladalaTheme.Spacing.l) {
                    GlassStylePicker()
                        .padding(PaladalaTheme.Spacing.l)
                        .paladalaGlassSurface(in: panel)
                    VStack(spacing: PaladalaTheme.Spacing.m) {
                        Toggle("彈幕", systemImage: "text.bubble", isOn: $danmakuEnabled)
                        Divider()
                        Toggle("後臺音訊", systemImage: "speaker.wave.2", isOn: $backgroundAudio)
                        Divider()
                        Toggle("iCloud 同步", systemImage: "icloud", isOn: $iCloudSync)
                            .disabled(!sync.isAvailable)
                    }
                    .toggleStyle(.switch)
                    .padding(PaladalaTheme.Spacing.l)
                    .paladalaGlassSurface(in: panel)
                }
            }
        }
    }

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: PaladalaTheme.heroRadius, style: .continuous)
    }
}
