import SwiftUI
import NukeroSchema

/// "Запасные серверы": one list, automatic order by default. Dragging a row (or ↑/↓ on its grip)
/// switches to the owner's order; each row has a «использовать» switch, and excluded servers are
/// never picked automatically. Sakuga mecha-lock motion: the lifted row tilts back under pink
/// corner brackets, siblings slide aside with a skew, and the drop slams in with «ガシャン!».
struct BackupServersSheet: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SakugaStageContainer {
            BackupServersContent(vm: vm) { dismiss() }
        }
        .frame(width: 520)
        .frame(minHeight: 460, idealHeight: 580)
    }
}

private struct BackupServersContent: View {
    @Bindable var vm: NukeroViewModel
    let close: () -> Void

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var items: [String] = []
    @State private var excluded: Set<String> = []
    @State private var isCustom: Bool = false
    @State private var loaded = false

    @State private var dragId: String?
    @State private var dragOffset: CGFloat = 0
    @State private var slamId: String?
    @State private var slamWordId: String?
    @State private var listFrame: CGRect = .zero
    @State private var isSaving = false
    @FocusState private var focusedGrip: String?

    private static let rowHeight: CGFloat = 54
    private static let rowGap: CGFloat = 6
    private var step: CGFloat { Self.rowHeight + Self.rowGap }
    private var calm: Bool { quietMode || reduceMotion }

    private var serversById: [String: ServerProfile] {
        Dictionary(vm.servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 14)

            Rectangle().fill(SakugaTheme.divider).frame(height: 1)

            ScrollView {
                list
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
            }
            .scrollDisabled(dragId != nil)

            Rectangle().fill(SakugaTheme.divider).frame(height: 1)

            footer
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .background(SakugaTheme.background)
        .onAppear(perform: load)
    }

    // MARK: - Header / footer

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Запасные серверы"))
                    .font(VGTokens.Typography.sectionTitle)
                    .foregroundStyle(SakugaTheme.ink)
                Spacer()
                VGStatusBadge(isCustom ? L("Ваш порядок") : L("Автоматически"), tone: isCustom ? .warning : .neutral)
            }
            Text(L("Если текущий сервер перестанет отвечать, Nukero переключится на первый доступный сервер из этого списка. Перетащите, чтобы задать свой порядок."))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
                .fixedSize(horizontal: false, vertical: true)
            if let active = vm.activeServer {
                Text(L("Сейчас: %@", active.name))
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(SakugaTheme.dim)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(L("Выключенные серверы автоматически не выбираются никогда"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if isCustom {
                Button(L("Вернуть автопорядок")) { resetToAutomatic() }
                    .buttonStyle(.plain)
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(SakugaTheme.accentText)
            }
            SakugaButton(L("Отмена"), variant: .secondary, compact: true) { close() }
            SakugaButton(L("Готово"), variant: .primary, impact: .medium, compact: true, isLoading: isSaving) {
                Task { await save() }
            }
            .disabled(isSaving || dragId != nil)
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - List

    private var list: some View {
        VStack(spacing: Self.rowGap) {
            if items.isEmpty {
                Text(L("Добавьте ещё серверы — тогда будет на что переключаться."))
                    .font(VGTokens.Typography.body)
                    .foregroundStyle(SakugaTheme.dim)
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
            ForEach(Array(items.enumerated()), id: \.element) { index, id in
                if let server = serversById[id] {
                    row(server, index: index)
                        .offset(y: rowOffset(id: id, index: index))
                        .zIndex(dragId == id ? 10 : 0)
                }
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { listFrame = geo.frame(in: .named("sakugaStage")) }
                    .onChange(of: geo.frame(in: .named("sakugaStage"))) { _, frame in listFrame = frame }
            }
        )
        .coordinateSpace(name: "backupList")
    }

    private func rank(of id: String) -> Int? {
        guard !excluded.contains(id) else { return nil }
        return items.filter { !excluded.contains($0) }.firstIndex(of: id).map { $0 + 1 }
    }

    private func row(_ server: ServerProfile, index: Int) -> some View {
        let id = server.id
        let isDragged = dragId == id
        let isExcluded = excluded.contains(id)
        let shift = siblingShift(id: id, index: index)

        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(rank(of: id).map { "\($0)" } ?? "—")
                    .font(.system(.body, design: .monospaced, weight: .bold))
                    .foregroundStyle(isExcluded ? SakugaTheme.dim : SakugaTheme.accentText)
                    .frame(width: 22)

                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(focusedGrip == id ? SakugaTheme.accentText : SakugaTheme.dim)
                    .frame(width: 22, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(focusedGrip == id ? SakugaTheme.accent : .clear, lineWidth: 1.5)
                    )
                    .focusable()
                    .focused($focusedGrip, equals: id)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { move(id, by: -1); return .handled }
                    .onKeyPress(.downArrow) { move(id, by: 1); return .handled }
                    .help(L("Перетащите или используйте ↑ ↓"))
                    .accessibilityLabel(L("Переместить %@", server.name))

                VStack(alignment: .leading, spacing: 2) {
                    Text(server.name)
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(SakugaTheme.ink)
                        .lineLimit(1)
                    Text(server.protocolDisplay)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(SakugaTheme.dim)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                pingLabel(id)
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(id))

            SakugaCompactToggle(
                isOn: Binding(
                    get: { !excluded.contains(id) },
                    set: { use in
                        if use { excluded.remove(id) } else { excluded.insert(id) }
                    }
                ),
                label: L("Использовать %@", server.name)
            )
        }
        .padding(.horizontal, 12)
        .frame(height: Self.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                .fill(isDragged ? SakugaTheme.surface2 : SakugaTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                .strokeBorder(isDragged ? SakugaTheme.primary : SakugaTheme.divider, lineWidth: isDragged ? 2 : 1)
        )
        .overlay {
            if isDragged && !calm {
                CornerBrackets()
                    .stroke(SakugaTheme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .padding(-5)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .trailing) {
            if slamWordId == id {
                Text("ガシャン!")
                    .font(.system(size: 20, weight: .black, design: .rounded))
                    .foregroundStyle(SakugaTheme.accent)
                    .rotationEffect(.degrees(-9))
                    .offset(x: -70, y: -22)
                    .transition(.scale(scale: 2.4).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .opacity(isExcluded && !isDragged ? 0.5 : 1)
        .scaleEffect(isDragged && !calm ? 1.03 : (slamId == id ? 0.97 : 1))
        .rotation3DEffect(.degrees(isDragged && !calm ? 9 : 0), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
        .transformEffect(calm ? .identity : CGAffineTransform(a: 1, b: 0, c: shift * 0.12, d: 1, tx: 0, ty: 0))
        .shadow(color: .black.opacity(isDragged ? 0.35 : 0), radius: isDragged ? 14 : 0, y: isDragged ? 10 : 0)
        .animation(calm ? nil : .spring(response: 0.28, dampingFraction: 0.72), value: items)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: L("Выше")) { move(id, by: -1) }
        .accessibilityAction(named: L("Ниже")) { move(id, by: 1) }
    }

    @ViewBuilder
    private func pingLabel(_ id: String) -> some View {
        if let ping = vm.serverLatencies[id] {
            let tint = !ping.reachable ? VGTokens.Colors.statusDanger
                : ((ping.latencyMs ?? 999) < 80 ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusWarning)
            HStack(spacing: 5) {
                Text(ping.reachable ? (ping.latencyMs.map { L("%@ мс", "\($0)") } ?? "—") : L("нет ответа"))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(SakugaTheme.dim)
                Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
            }
        } else if vm.isPingingServers {
            SakugaCompactSpinner()
        }
    }

    // MARK: - Drag

    private func targetIndex(from start: Int) -> Int {
        let moved = Int((dragOffset / step).rounded())
        return min(max(start + moved, 0), items.count - 1)
    }

    /// -1 / +1 for rows that slide aside while another row is dragged over them.
    private func siblingShift(id: String, index: Int) -> CGFloat {
        guard let dragId, dragId != id, let start = items.firstIndex(of: dragId) else { return 0 }
        let target = targetIndex(from: start)
        if start < index && index <= target { return -1 }
        if target <= index && index < start { return 1 }
        return 0
    }

    private func rowOffset(id: String, index: Int) -> CGFloat {
        if dragId == id { return dragOffset }
        return siblingShift(id: id, index: index) * step
    }

    private func dragGesture(_ id: String) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("backupList"))
            .onChanged { value in
                if dragId == nil {
                    withAnimation(calm ? nil : .spring(response: 0.22, dampingFraction: 0.6)) { dragId = id }
                }
                withAnimation(calm ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.8)) {
                    dragOffset = value.translation.height
                }
            }
            .onEnded { _ in
                guard let start = items.firstIndex(of: id) else { dragId = nil; return }
                let target = targetIndex(from: start)
                var next = items
                next.remove(at: start)
                next.insert(id, at: target)
                withAnimation(calm ? nil : .spring(response: 0.26, dampingFraction: 0.62)) {
                    if target != start {
                        items = next
                        isCustom = true
                    }
                    dragId = nil
                    dragOffset = 0
                }
                if target != start { slam(id, at: target) }
            }
    }

    private func move(_ id: String, by delta: Int) {
        guard let start = items.firstIndex(of: id) else { return }
        let target = min(max(start + delta, 0), items.count - 1)
        guard target != start else { return }
        withAnimation(calm ? nil : .spring(response: 0.26, dampingFraction: 0.66)) {
            items.remove(at: start)
            items.insert(id, at: target)
            isCustom = true
        }
        slam(id, at: target)
        focusedGrip = id
    }

    private func slam(_ id: String, at index: Int) {
        guard !calm else { return }
        let y = Double(listFrame.minY) + Double(index) * Double(step) + Double(Self.rowHeight) / 2
        let x = Double(listFrame.minX) + 60
        fx?.lines(x: x, y: y, n: 6, dir: .pi, len: 40, spread: 22, life: 0.28)
        fx?.shards(x: Double(listFrame.maxX) - 90, y: y, n: 6, speed: 160, size: 4, life: 0.6)
        withAnimation(.spring(response: 0.16, dampingFraction: 0.45)) {
            slamId = id
            slamWordId = id
        }
        fx?.later(ms: 140) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.55)) { slamId = nil }
        }
        fx?.later(ms: 650) {
            withAnimation(.easeOut(duration: 0.2)) { if slamWordId == id { slamWordId = nil } }
        }
    }

    // MARK: - State

    private func autoOrder() -> [String] {
        FailoverPreview.displayOrder(servers: vm.servers, activeId: vm.activeServer?.id, latencies: vm.serverLatencies).map(\.id)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        let order = vm.failoverBackupOrder
        isCustom = order != nil
        items = FailoverPreview.displayOrder(
            servers: vm.servers, activeId: vm.activeServer?.id, latencies: vm.serverLatencies, order: order
        ).map(\.id)
        excluded = vm.failoverExcluded
        if vm.serverLatencies.isEmpty && !vm.isPingingServers {
            Task { await vm.pingAllServers(silent: true) }
        }
    }

    private func resetToAutomatic() {
        withAnimation(calm ? nil : .spring(response: 0.3, dampingFraction: 0.7)) {
            items = autoOrder()
            isCustom = false
        }
    }

    private func save() async {
        let known = Set(vm.servers.map(\.id))
        let order: [String]? = isCustom ? items.filter { known.contains($0) } : nil
        let excludedIds = excluded.filter { known.contains($0) }.sorted()
        isSaving = true
        let ok = await vm.setFailoverBackups(order: order, excluded: excludedIds)
        isSaving = false
        if ok { close() }
    }
}

/// Four corner "lock" brackets around the lifted row.
private struct CornerBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        let l: CGFloat = 12
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l)); p.addLine(to: CGPoint(x: rect.minX, y: rect.minY)); p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - l)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        p.move(to: CGPoint(x: rect.minX + l, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        return p
    }
}
