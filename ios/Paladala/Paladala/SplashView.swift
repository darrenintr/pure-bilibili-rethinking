import SwiftUI

/// The launch artwork now lives on the first-run pages. It never hides
/// the feed or requires a timer to make the app usable.
struct OnboardingBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            PaladalaTheme.canvas
            LinearGradient(
                colors: [.indigo.opacity(0.16), .cyan.opacity(0.10), .clear, .blue.opacity(0.08)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [.purple.opacity(scheme == .dark ? 0.28 : 0.14), .clear],
                center: UnitPoint(x: 0.9, y: 0.32), startRadius: 0, endRadius: 300
            )
        }
        .accessibilityHidden(true)
    }
}

/// A single refractive foreground over static colour, shared by all pages.
struct OnboardingArtwork: View {
    let symbol: String?

    var body: some View {
        Color.clear
            .aspectRatio(1.35, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    let side = geometry.size.height
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: side * 0.69)
                            .offset(x: -side * 0.25, y: -side * 0.07)
                        Circle()
                            .fill(LinearGradient(colors: [.purple, .indigo], startPoint: .top, endPoint: .bottom))
                            .frame(width: side * 0.52)
                            .offset(x: side * 0.28, y: side * 0.15)
                        Ellipse()
                            .stroke(.white.opacity(0.65), lineWidth: 1.5)
                            .frame(width: side * 1.29, height: side * 0.51)
                            .rotationEffect(.degrees(-22))
                        if let symbol {
                            Image(systemName: symbol)
                                .font(.system(size: side * 0.31, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: side * 0.68, height: side * 0.68)
                                .paladalaGlassSurface(in: RoundedRectangle(cornerRadius: side * 0.19, style: .continuous))
                        } else {
                            television(size: side * 0.79)
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
            .accessibilityHidden(true)
    }

    private func television(size: CGFloat) -> some View {
        ZStack {
            HStack(spacing: size * 0.19) {
                antenna(size: size).rotationEffect(.degrees(-36), anchor: .bottom)
                antenna(size: size).rotationEffect(.degrees(36), anchor: .bottom)
            }
            .offset(y: -size * 0.43)

            HStack(spacing: size * 0.22) {
                ForEach(0..<2, id: \.self) { _ in
                    Capsule()
                        .fill(Color(uiColor: .label))
                        .frame(width: size * 0.078, height: size * 0.19)
                }
            }
            .frame(width: size, height: size * 0.72)
            .paladalaGlassSurface(in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        }
        .offset(y: size * 0.05)
    }

    private func antenna(size: CGFloat) -> some View {
        Capsule()
            .fill(.indigo.gradient)
            .frame(width: size * 0.065, height: size * 0.29)
    }
}

#Preview {
    OnboardingView(onFinish: {})
}
