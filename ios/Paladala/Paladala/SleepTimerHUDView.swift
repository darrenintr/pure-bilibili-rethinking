//
//  SleepTimerHUDView.swift
//
//  Small overlay HUD shown while the sleep timer is counting
//  down.  Observes ONLY its own `SleepTimer` so the parent
//  `PlayerView` is not re-evaluated every tick — that's what
//  keeps the countdown cheap.
//

import SwiftUI

struct SleepTimerHUDView: View {
    @ObservedObject var timer: SleepTimer

    var body: some View {
        HStack(spacing: PaladalaTheme.Spacing.xs) {
            HStack(spacing: PaladalaTheme.Spacing.s) {
                Image(systemName: timer.phase == .fading ? "moon.zzz.fill" : "moon.zzz")
                    .font(.caption.weight(.semibold))
                Text(formatMMSS(timer.remainingSeconds))
                    .font(.footnote.weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, PaladalaTheme.Spacing.m)
            .frame(minHeight: 44)
            .background(.black.opacity(0.72), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                Text("\(timer.remainingSeconds / 60) 分 \(timer.remainingSeconds % 60) 秒後自動暫停")
            )

            Button {
                timer.cancel()
            } label: {
                Text(L10n.common.cancel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, PaladalaTheme.Spacing.m)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(PlayerOverlayGlassButtonStyle())
        }
    }

    private func formatMMSS(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%02d:%02d", m, s)
    }
}
