import SwiftUI

struct PaladalaGlassButtonStyle: ButtonStyle {
    let materialDesign: MaterialDesign
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, PaladalaTheme.Spacing.l)
            .padding(.vertical, PaladalaTheme.Spacing.m)
            .paladalaGlassSurface(in: Capsule(), interactive: true)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(
                reduceMotion ? nil : .easeOut(duration: 0.08),
                value: configuration.isPressed
            )
    }
}

/// Spring-bounce press feedback for inline buttons. Heavier scale
/// (0.92) and a springier easing than `PaladalaGlassButtonStyle`,
/// so taps on follow / like / favourite / watch-later targets
/// feel tactile. Compose with `.buttonStyle(.plain)` + your
/// custom chrome — this style only owns the press animation.
///
/// Reduce Motion short-circuits the scale so accessibility users
/// still get the press state through the visual highlight only.
struct PaladalaPressBounceButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        // Apple Music / Photos press feedback: a gentle scale dip
        // with a slight opacity fade. Replaces the old Street
        // hard-edge x/y offset, which read as a print artifact
        // rather than a touch response.
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.75),
                value: configuration.isPressed
            )
    }
}

extension EnvironmentValues {
    @Entry var paladalaGlassStyle: GlassStyle = .liquid
    @Entry fileprivate var insidePaladalaCard = false
}

/// Read the scene's preference as a SwiftUI dependency, including for
/// already-mounted tabs. Never replace an interactive view when it changes.
private struct PaladalaGlassSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.paladalaGlassStyle) private var style
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Switching materials must not replace a slider or toggle in use.
            let liquid = style == .liquid && !reduceTransparency
            content
                .background {
                    if !liquid { fallback }
                }
                .glassEffect(liquid ? .regular.tint(tint).interactive(interactive) : .identity, in: shape)
        } else {
            content.background { fallback }
        }
        #else
        content.background { fallback }
        #endif
    }

    @ViewBuilder
    private var fallback: some View {
        if reduceTransparency || style == .clear {
            shape.fill(tint ?? PaladalaTheme.cardBackground)
        } else {
            shape.fill(style.material ?? .regularMaterial)
                .overlay { shape.fill(tint ?? .clear) }
        }
    }
}

/// An attached video inside a post shares the outer surface. Stacking
/// two refractive layers would blur the post and add a second render pass.
private struct PaladalaCard: ViewModifier {
    @Environment(\.insidePaladalaCard) private var nested
    let shape: RoundedRectangle
    let tint: Color?

    func body(content: Content) -> some View {
        if nested {
            content.background(tint ?? .clear, in: shape)
        } else {
            content
                .environment(\.insidePaladalaCard, true)
                .paladalaGlassSurface(in: shape, tint: tint)
        }
    }
}

struct PaladalaGlassContainer<Content: View>: View {
    let materialDesign: MaterialDesign
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct PaladalaButton: ViewModifier {
    @Environment(\.paladalaGlassStyle) private var style
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let prominent: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), style == .liquid, !reduceTransparency {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
        } else {
            content.buttonStyle(PaladalaGlassButtonStyle(materialDesign: .liquidGlass))
        }
    }
}

struct PaladalaBackdrop: View, Equatable {
    @Environment(\.colorScheme) private var envColorScheme
    /// Test-only override. When `nil`, body uses `envColorScheme`
    /// (production path). When non-nil, body uses the override
    /// (unit-test path via `PaladalaBackdrop.scheme(_:)`).
    private var overrideColorScheme: ColorScheme?

    /// Designated init — production callers use `PaladalaBackdrop()`.
    /// `colorScheme` is only used by tests via the `.scheme(_:)`
    /// factory; the production `@Environment` path ignores it.
    init(colorScheme: ColorScheme? = nil) {
        self.overrideColorScheme = colorScheme
    }

    /// Resolved color scheme. `overrideColorScheme` wins so the
    /// `Equatable` test is deterministic under unit-test conditions
    /// (no `@Environment` injection).
    var colorScheme: ColorScheme {
        overrideColorScheme ?? envColorScheme
    }

    /// Equatable — keyed on the resolved color scheme. PR-A audit #10
    /// relies on this so `RootView.body` re-evaluations are skipped
    /// when the backdrop's color scheme is unchanged.
    ///
    /// PR-C Task 5: marked `nonisolated` so the `==` operator
    /// satisfies the `Equatable` protocol's nonisolated
    /// requirement (Swift 6's strict check rejects a
    /// @MainActor-isolated operator where the protocol asks
    /// for a nonisolated one).  The body wraps the
    /// `colorScheme` access in `MainActor.assumeIsolated`
    /// because the call sites are always on the main thread
    /// (XCTest's `XCTAssertEqual` runs on main; SwiftUI's
    /// diffing for `View` re-evaluation also runs on main).
    nonisolated static func == (lhs: PaladalaBackdrop, rhs: PaladalaBackdrop) -> Bool {
        MainActor.assumeIsolated {
            lhs.colorScheme == rhs.colorScheme
        }
    }

    /// Test seam — returns a backdrop with an explicit `colorScheme`
    /// for the `Equatable` test. Not for production use.
    static func scheme(_ scheme: ColorScheme) -> PaladalaBackdrop {
        PaladalaBackdrop(colorScheme: scheme)
    }

    var body: some View {
        PaladalaTheme.canvas
            .overlay {
                LinearGradient(
                    colors: [.blue.opacity(0.13), .indigo.opacity(0.06), .clear],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

extension View {
    func paladalaGlassSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(PaladalaGlassSurface(shape: shape, tint: tint, interactive: interactive))
    }

    func paladalaGlassGroup() -> some View {
        PaladalaGlassContainer(materialDesign: .liquidGlass, spacing: PaladalaTheme.Spacing.xs) {
            self
        }
    }

    func paladalaButton(prominent: Bool = false) -> some View {
        modifier(PaladalaButton(prominent: prominent))
    }

    func paladalaCardSurface(
        _ design: MaterialDesign,
        cornerRadius: CGFloat = PaladalaTheme.cardRadius,
        tint: Color? = nil,
        stroke: Color? = nil,
        strokeWidth: CGFloat = 0.5
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: PaladalaTheme.cornerStyle)
        return self
            .modifier(PaladalaCard(shape: shape, tint: tint))
            .overlay {
                if let stroke {
                    shape.strokeBorder(stroke, lineWidth: strokeWidth)
                }
            }
    }

    /// Keep root titles beside toolbar actions on every tab.
    func paladalaTabTitle(_ tab: MainTab) -> some View {
        navigationTitle(tab.title)
            .toolbarTitleDisplayMode(.inlineLarge)
    }

    // Native bars automatically adapt to the running iOS version.
    @ViewBuilder
    func paladalaNavBarGlass(_ design: MaterialDesign = .liquidGlass) -> some View {
        self
    }

    @ViewBuilder
    func paladalaToolbarGlass(_ design: MaterialDesign = .liquidGlass) -> some View {
        self
    }

    func paladalaListChrome() -> some View {
        self
            .scrollContentBackground(.hidden)
            .listStyle(.insetGrouped)
            .background(PaladalaTheme.canvas)
    }

    func paladalaListRowChrome() -> some View { self }

    func paladalaToggleStyle() -> some View {
        self.toggleStyle(.switch)
    }

    @ViewBuilder
    func paladalaTabBarBehavior() -> some View {
        // Force `.never` — iOS 26's automatic minimize collapses the
        // bar to a single capsule (only the active tab), which hid the
        // other three tabs and read as "the tab bar is broken/empty".
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.tabBarMinimizeBehavior(.never)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func paladalaSelectionChip(
        isSelected: Bool,
        design: MaterialDesign
    ) -> some View {
        // Native capsule chip — glass in liquid mode, tinted
        // capsule when selected.
        self
            .font(PaladalaTheme.IOSNative.subheadline)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .paladalaGlassSurface(
                in: Capsule(),
                tint: isSelected ? Color.accentColor : nil,
                interactive: true
            )
    }

    func paladalaBackdrop() -> some View {
        self.background {
            PaladalaBackdrop()
        }
    }

    @ViewBuilder
    func paladalaSheetGlass() -> some View {
        // Keep the native sheet appearance and corner geometry on iOS 26.
        if #available(iOS 26.0, *) {
            self
        } else {
            self.presentationBackground(.regularMaterial)
        }
    }

    func paladalaShimmer(active: Bool = true) -> some View {
        self.opacity(active ? 0.72 : 1)
    }

    @ViewBuilder
    func paladalaSectionHeader() -> some View {
        self
            .font(.title3.weight(.bold))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    func paladalaActionPill(accent: Color = PaladalaTheme.biliPink) -> some View {
        self
    }
}

/// Settings and onboarding use the same discrete levels and persistence.
struct GlassStylePicker: View {
    var showsPreview = false
    @AppStorage(GlassStyle.storageKey) private var style: GlassStyle = .liquid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // Keep dragging local so updating every mounted card cannot interrupt
    // the gesture. Accessibility adjustments can arrive without a drag.
    @State private var draft: GlassStyle?
    private var displayedStyle: GlassStyle { draft ?? style }

    private func select(_ newValue: GlassStyle) {
        guard style != newValue else { return }
        style = newValue
        ICloudSync.shared.mirror(key: GlassStyle.storageKey, value: newValue.rawValue)
    }

    private var level: Binding<Double> {
        Binding(
            get: { Double(displayedStyle.level) },
            set: { value in
                let selection = GlassStyle(level: Int(value.rounded()))
                guard displayedStyle != selection else { return }
                Haptics.selection()
                if draft == nil {
                    select(selection)
                } else {
                    draft = selection
                }
            }
        )
    }

    private func editingChanged(_ editing: Bool) {
        if editing {
            draft = style
        } else if let draft {
            select(draft)
            self.draft = nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PaladalaTheme.Spacing.s) {
            HStack {
                Text("玻璃強度")
                Spacer()
                Menu {
                    Picker("玻璃強度", selection: Binding(get: { style }, set: { select($0) })) {
                        ForEach(GlassStyle.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(displayedStyle.title)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2.bold())
                    }
                }
                .accessibilityIdentifier("glassStyle.menu")
            }
            if showsPreview {
                preview.environment(\.paladalaGlassStyle, displayedStyle)
            }
            Slider(value: level, in: 0...Double(GlassStyle.allCases.count - 1),
                   step: 1, onEditingChanged: { editingChanged($0) })
                .accessibilityLabel("玻璃強度")
                .accessibilityValue(displayedStyle.title)
                .accessibilityIdentifier("glassStyle.slider")
            HStack {
                Text(GlassStyle.clear.title)
                Spacer()
                Text(GlassStyle.liquid.title)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)

            if reduceTransparency && displayedStyle != .clear {
                Text("已開啟「降低透明度」，目前使用不透明背景。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !GlassStyle.liquidAvailable && displayedStyle == .liquid {
                Text("液態玻璃需要 iOS 26，目前使用毛玻璃。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // A contrasting background makes material thickness visible even when
    // the surrounding Settings list has a flat, opaque system background.
    private var preview: some View {
        ZStack {
            LinearGradient(colors: [.cyan, .blue, .indigo, .purple],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Ellipse()
                .stroke(.white.opacity(0.65), lineWidth: 1.5)
                .frame(width: 210, height: 54)
                .rotationEffect(.degrees(-16))
            Text("paladala")
                .font(.system(.title3, design: .rounded, weight: .bold))
                .padding(.horizontal, 28)
                .padding(.vertical, 10)
                .paladalaGlassSurface(in: Capsule())
        }
        .frame(minHeight: 86)
        .clipShape(RoundedRectangle(cornerRadius: PaladalaTheme.cardRadius, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
