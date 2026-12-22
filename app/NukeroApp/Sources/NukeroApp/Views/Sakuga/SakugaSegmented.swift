import SwiftUI

/// Flash-step segmented bar (after the sakuga-vfx `segmented` preset): the ink pill dashes off with
/// «シュンッ!», three lavender afterimages streak to the new segment, and the pill lands with a tilted
/// skid-brake, «キュッ!» and a pink sparkle. Calm mode (quiet setting / Reduce Motion) just slides.
public struct SakugaSegmented<ID: Hashable>: View {
    public struct Item: Identifiable {
        public let id: ID
        public let title: String
        public init(id: ID, title: String) {
            self.id = id
            self.title = title
        }
    }

    let items: [Item]
    @Binding var selection: ID
    let label: String
    /// Thin outline and no offset shadow, for a filter that sits next to a list.
    let light: Bool

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var frames: [ID: CGRect] = [:]
    @State private var thumbVisible = true
    @State private var tilt: Double = 0
    @State private var tiltAnchor: UnitPoint = .bottom
    @State private var ghosts: [CGRect] = []
    @State private var ghostsVisible = false
    @State private var word: (text: String, at: CGPoint)?
    @State private var seq = 0
    @State private var stageRect = StageFrameBox()
    @FocusState private var focused: Bool

    public init(items: [Item], selection: Binding<ID>, label: String, light: Bool = false) {
        self.items = items
        _selection = selection
        self.label = label
        self.light = light
    }

    private var calm: Bool { quietMode || reduceMotion }
    private var height: CGFloat { light ? 30 : 36 }

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isOn = item.id == selection
                Button {
                    select(item.id)
                } label: {
                    Text(item.title)
                        .font(.system(size: light ? 12 : 13, weight: .heavy, design: .rounded))
                        .foregroundStyle(isOn && thumbVisible ? SakugaTheme.card : SakugaTheme.ink)
                        .lineLimit(1)
                        .padding(.horizontal, light ? 11 : 13)
                        .frame(maxHeight: .infinity)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { frames[item.id] = geo.frame(in: .named("sakugaSegmented")) }
                            .onChange(of: geo.frame(in: .named("sakugaSegmented"))) { _, rect in frames[item.id] = rect }
                    }
                )
            }
        }
        .padding(light ? 3 : 4)
        .frame(height: height)
        .background(alignment: .topLeading) { thumbLayer }
        .background(Capsule().fill(SakugaTheme.card))
        .overlay(Capsule().strokeBorder(light ? SakugaTheme.divider : SakugaTheme.ink, lineWidth: light ? 1.5 : 2.5))
        .background(Capsule().fill(light ? .clear : SakugaTheme.softShadow).offset(x: 4, y: 5))
        .overlay(alignment: .topLeading) { wordLayer }
        .coordinateSpace(name: "sakugaSegmented")
        .sakugaStageFrame(stageRect)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay(Capsule().strokeBorder(SakugaTheme.accent, lineWidth: focused ? 2 : 0).padding(-4))
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var thumbLayer: some View {
        ZStack(alignment: .topLeading) {
            if ghostsVisible {
                ForEach(Array(ghosts.enumerated()), id: \.offset) { index, rect in
                    Capsule()
                        .fill([Color(red: 0.353, green: 0.322, blue: 0.788), Color(red: 0.49, green: 0.467, blue: 0.941), Color(red: 0.773, green: 0.753, blue: 1.0)][index % 3])
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .transition(.opacity)
                }
            }
            if let rect = frames[selection] {
                Capsule()
                    .fill(SakugaTheme.ink)
                    .frame(width: rect.width, height: rect.height)
                    .rotationEffect(.degrees(tilt), anchor: tiltAnchor)
                    .offset(x: rect.minX, y: rect.minY)
                    .opacity(thumbVisible ? 1 : 0)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var wordLayer: some View {
        if let word {
            Text(word.text)
                .font(.system(size: 20, weight: .black, design: .rounded))
                .foregroundStyle(SakugaTheme.accent)
                .shadow(color: SakugaTheme.background, radius: 0, x: 1.5, y: 1.5)
                .rotationEffect(.degrees(-9))
                .fixedSize()
                .offset(x: word.at.x, y: word.at.y)
                .transition(.scale(scale: 2.2).combined(with: .opacity))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func step(_ delta: Int) {
        guard let index = items.firstIndex(where: { $0.id == selection }) else { return }
        let next = min(max(index + delta, 0), items.count - 1)
        select(items[next].id)
    }

    private func select(_ id: ID) {
        guard id != selection else { return }
        let from = frames[selection]
        let to = frames[id]
        let oldIndex = items.firstIndex(where: { $0.id == selection }) ?? 0
        let newIndex = items.firstIndex(where: { $0.id == id }) ?? 0
        let dir: Double = newIndex > oldIndex ? 1 : -1

        guard !calm, let from, let to else {
            withAnimation(calm ? .easeInOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.8)) { selection = id }
            return
        }
        seq += 1
        let n = seq
        // Beat 1: launch.
        withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) {
            word = ("シュンッ!", CGPoint(x: from.midX - 30, y: -30))
        }
        // Beat 2: flash-step afterimages.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
            guard n == seq else { return }
            thumbVisible = false
            selection = id
            let width = max(from.width, to.width) * 1.1
            ghosts = (0..<3).map { k in
                let u = CGFloat(k) / 2
                let x = from.minX + (to.minX - from.minX) * u
                return CGRect(x: x, y: from.minY, width: width, height: from.height)
            }
            withAnimation(.easeOut(duration: 0.06)) { ghostsVisible = true }
            withAnimation(.easeIn(duration: 0.08).delay(0.05)) { ghostsVisible = false }
        }
        // Beat 3: skid-brake landing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) {
            guard n == seq else { return }
            tiltAnchor = dir > 0 ? .bottomTrailing : .bottomLeading
            tilt = dir * 28
            thumbVisible = true
            withAnimation(.spring(response: 0.3, dampingFraction: 0.45)) { tilt = 0 }
            withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) {
                word = ("キュッ!", CGPoint(x: to.midX - 24, y: -32))
            }
        }
        // Beat 4: lock sparkle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.37) {
            guard n == seq else { return }
            withAnimation(.easeOut(duration: 0.2)) { word = nil }
        }
        if let fx {
            fx.later(ms: 380) {
                fx.kira(x: Double(stageRect.rect.minX + to.maxX) - 10, y: Double(stageRect.rect.minY + to.minY) - 8, r: 12, life: 0.7)
            }
        }
    }
}
