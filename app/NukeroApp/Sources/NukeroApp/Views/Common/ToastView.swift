import SwiftUI

public struct ToastView: View {
    let message: String
    let isError: Bool

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var stageRect = StageFrameBox()
    @State private var slideX: CGFloat = -220
    @State private var stretchX: CGFloat = 1.28
    @State private var stretchY: CGFloat = 0.82
    @State private var didFireLand: Bool = false

    public var body: some View {
        HStack(spacing: VGTokens.Spacing.inlineGap) {
            ZStack {
                Circle()
                    .fill(isError ? VGTokens.Colors.statusDanger : SakugaTheme.primary)
                    .frame(width: 24, height: 24)
                    .overlay(Circle().strokeBorder(SakugaTheme.ink, lineWidth: 1.8))

                Image(systemName: isError ? "exclamationmark" : "checkmark")
                    .foregroundStyle(VGTokens.Colors.textOnAccent)
                    .font(VGTokens.Typography.toastIcon)
                    .accessibilityHidden(true)
            }

            Text(message)
                .font(VGTokens.Typography.toastTitle)
                .foregroundStyle(SakugaTheme.ink)
                .lineLimit(2)
        }
        .padding(.horizontal, VGPrimitives.Space.s14)
        .padding(.vertical, VGPrimitives.Space.s8)
        .sakugaSurface(
            cornerRadius: SakugaTheme.Metrics.controlRadius,
            borderWidth: SakugaTheme.Metrics.borderWidth,
            borderColor: isError ? VGTokens.Colors.statusDanger : SakugaTheme.ink,
            shadowColor: isError ? VGTokens.Colors.statusDanger.opacity(0.35) : SakugaTheme.softShadow,
            shadowOffset: SakugaTheme.Metrics.compactShadowOffset,
            backgroundColor: SakugaTheme.card
        )
        .scaleEffect(x: stretchX, y: stretchY)
        .offset(x: slideX)
        .sakugaStageFrame(stageRect)
        .onAppear {
            let calm = quietMode || reduceMotion
            if calm {
                slideX = 0
                stretchX = 1.0
                stretchY = 1.0
                return
            }
            slideX = -180
            stretchX = 1.24
            stretchY = 0.84
            withAnimation(.spring(response: 0.34, dampingFraction: 0.62)) {
                slideX = 0
                stretchX = 1.0
                stretchY = 1.0
            }
            if !didFireLand {
                didFireLand = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    fx?.triggerToastLand(rect: stageRect.rect, isError: isError)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
