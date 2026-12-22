import SwiftUI

/// Wraps a window or popover root with the unified Sakuga VFX canvas overlay
/// and a named `"sakugaStage"` coordinate space.
/// Uses a lazy `@StateObject` holder (a plain, never-publishing box: `@State` would build a throwaway
/// engine on every parent re-init) so `engine` is allocated once. The engine itself is `@Observable`
/// and only `SakugaCanvasLayer` reads `hasActiveEffects`, so `idle <-> active` never re-evaluates `content`.
public struct SakugaStageContainer<Content: View>: View {
    @MainActor
    private final class EngineHolder: ObservableObject {
        let engine: SakugaFXEngine
        init(isPopover: Bool) {
            self.engine = SakugaFXEngine(isPopover: isPopover)
        }
    }

    @StateObject private var holder: EngineHolder
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let content: Content

    public init(isPopover: Bool = false, @ViewBuilder content: () -> Content) {
        _holder = StateObject(wrappedValue: EngineHolder(isPopover: isPopover))
        self.content = content()
    }

    public var body: some View {
        content
            .environment(\.sakugaFX, holder.engine)
            .overlay {
                SakugaCanvasLayer(engine: holder.engine)
            }
            .coordinateSpace(name: "sakugaStage")
        .onAppear {
            holder.engine.isCalm = quietMode || reduceMotion
        }
        .onChange(of: quietMode) { _, newValue in
            holder.engine.isCalm = newValue || reduceMotion
        }
        .onChange(of: reduceMotion) { _, newValue in
            holder.engine.isCalm = quietMode || newValue
        }
    }
}

/// Isolated observer for `engine.hasActiveEffects` so TimelineView pausing/resuming
/// only invalidates the Canvas layer itself.
struct SakugaCanvasLayer: View {
    let engine: SakugaFXEngine
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TimelineView(.animation(paused: !engine.hasActiveEffects)) { timeline in
            Canvas { context, size in
                engine.render(in: &context, size: size, date: timeline.date, colorScheme: colorScheme)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Non-observable reference box holding a view's frame in `"sakugaStage"` coordinates.
/// Updating `box.rect` during scroll or layout never triggers SwiftUI state invalidations;
/// effects read `box.rect` on demand when the user interacts with the control.
@MainActor
public final class StageFrameBox {
    public var rect: CGRect = .zero
    public init() {}
}

/// Captures a view's frame in `"sakugaStage"` coordinates without interfering with layout
/// or triggering SwiftUI view body re-evaluations on scroll.
public struct SakugaFrameReader: ViewModifier {
    let box: StageFrameBox

    public func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            box.rect = geo.frame(in: .named("sakugaStage"))
                        }
                        .onChange(of: geo.frame(in: .named("sakugaStage"))) { _, newFrame in
                            box.rect = newFrame
                        }
                }
            )
    }
}

public extension View {
    func sakugaStageFrame(_ box: StageFrameBox) -> some View {
        modifier(SakugaFrameReader(box: box))
    }
}
