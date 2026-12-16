import SwiftUI
import NukeroSchema

// MARK: - Server row

/// What a server row can do; the Servers tab owns the sheets and confirmations behind each action.
struct ServerRowActions {
    var connect: () -> Void
    var pingAgain: () -> Void
    var antiDPI: (() -> Void)?
    var rename: () -> Void
    var export: () -> Void
    var replace: () -> Void
    var delete: (() -> Void)?
    var copyAddress: () -> Void
}

/// One compact server line on a shared column grid (flag · name · protocol · ping · menu). Clicking
/// it unfolds the technical details and the actions; «Подключить» appears on hover without shifting
/// the columns.
struct ServerRow<MenuContent: View>: View {
    let server: ServerProfile
    let ping: ServerPingResult?
    let isPinging: Bool
    let isExpanded: Bool
    let isActivating: Bool
    let activationLocked: Bool
    let onToggle: () -> Void
    let actions: ServerRowActions
    @ViewBuilder let menu: () -> MenuContent

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    static var chipWidth: CGFloat { 172 }
    static var statusWidth: CGFloat { 118 }

    private var calm: Bool { quietMode || reduceMotion }
    private var parts: (flag: String?, title: String) { ServerDisplayName.split(server.name) }
    private var unreachable: Bool { ping.map { !$0.reachable } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topLine
            if isExpanded {
                details
                    .transition(calm ? .opacity : .asymmetric(
                        insertion: .modifier(active: UnfurlModifier(progress: 0), identity: UnfurlModifier(progress: 1)),
                        removal: .opacity.animation(.easeIn(duration: 0.1))
                    ))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(hovering && !isExpanded ? SakugaTheme.surface2.opacity(0.55) : SakugaTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(borderColor, lineWidth: server.isActive || isExpanded ? 2 : 1.5)
        )
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(server.isActive ? VGTokens.Colors.statusProtected.opacity(0.35) : (isExpanded ? SakugaTheme.softShadow : .clear))
                .offset(x: 3, y: 4)
        )
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .onHover { hovering = $0 }
        .contextMenu { menu() }
    }

    private var borderColor: Color {
        if server.isActive { return VGTokens.Colors.statusProtected }
        if isExpanded { return SakugaTheme.ink }
        return hovering ? SakugaTheme.effectLine : SakugaTheme.divider
    }

    private var topLine: some View {
        HStack(spacing: 12) {
            Group {
                if let flag = parts.flag {
                    Text(flag).font(.system(size: 19))
                } else {
                    Image(systemName: "server.rack")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SakugaTheme.dim)
                }
            }
            .frame(width: 28)
            .accessibilityHidden(true)

            Text(parts.title)
                .font(VGTokens.Typography.bodyEmphasis)
                .foregroundStyle(SakugaTheme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .trailing) {
                    if !server.isActive && (hovering || isActivating) {
                        SakugaButton(L("Подключить"), systemImage: "bolt.fill", variant: .secondary, impact: .medium, compact: true, isLoading: isActivating) {
                            actions.connect()
                        }
                        .disabled(activationLocked)
                        .transition(.opacity)
                    }
                }

            Text(server.protocolDisplay)
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .foregroundStyle(SakugaTheme.dim)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
                .frame(width: Self.chipWidth, alignment: .leading)

            // A fixed slot even with nothing to show, so every row keeps the same columns.
            Color.clear
                .frame(width: Self.statusWidth, height: 1)
                .overlay(alignment: .trailing) { status }

            Menu { menu() } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(SakugaTheme.dim)
                    .frame(width: 30, height: 30)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Действия с сервером %@", server.name))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .onTapGesture { onToggle() }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: isExpanded ? L("Свернуть") : L("Подробнее")) { onToggle() }
    }

    @ViewBuilder
    private var status: some View {
        if server.isActive {
            VGStatusBadge(L("Активен"), tone: .protected, showDot: true)
        } else if let ping {
            if ping.reachable, let ms = ping.latencyMs {
                HStack(spacing: 7) {
                    PingBars(ms: ms)
                    Text(L("%@ мс", "\(ms)"))
                        .font(VGTokens.Typography.monoCaption.weight(.bold))
                        .foregroundStyle(SakugaTheme.dim)
                }
            } else {
                VGStatusBadge(L("нет ответа"), tone: .danger)
            }
        } else if isPinging {
            SakugaCompactSpinner()
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(SakugaTheme.divider).frame(height: 1)

            if unreachable {
                (Text(L("Не ответил на проверку.")).foregroundColor(VGTokens.Colors.statusDanger).fontWeight(.heavy)
                 + Text(" ") + Text(L("Часто так выглядит блокировка по протоколу: попробуйте «Защиту от DPI» или проверьте ещё раз позже.")))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(SakugaTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(VGTokens.Colors.statusDanger, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .topLeading)], alignment: .leading, spacing: 10) {
                detail(L("Адрес"), "\(server.host):\(server.port)", copy: true)
                detail(L("Протокол"), protocolLine)
                if let sni = server.sni, !sni.isEmpty { detail("SNI", sni) }
                if !server.isAmneziaWG { detail(L("Входной релей"), server.relayServerName ?? L("напрямую")) }
            }

            badges

            HStack(spacing: 8) {
                if !server.isActive {
                    SakugaButton(L("Подключить"), systemImage: "bolt.fill", variant: .primary, impact: .medium, compact: true, isLoading: isActivating) {
                        actions.connect()
                    }
                    .disabled(activationLocked)
                }
                if unreachable {
                    SakugaButton(L("Проверить ещё раз"), systemImage: "speedometer", variant: .secondary, compact: true, isLoading: isPinging) {
                        actions.pingAgain()
                    }
                    .disabled(isPinging)
                }
                if let antiDPI = actions.antiDPI {
                    SakugaButton(L("Защита от DPI…"), systemImage: "shield.lefthalf.filled", variant: .secondary, compact: true) { antiDPI() }
                }
                SakugaButton(L("Переименовать…"), systemImage: "pencil", variant: .secondary, compact: true) { actions.rename() }
                SakugaButton(L("Экспортировать / QR…"), systemImage: "qrcode", variant: .secondary, compact: true) { actions.export() }
                Spacer(minLength: 0)
                if let delete = actions.delete {
                    SakugaButton(L("Удалить"), systemImage: "trash", variant: .danger, compact: true) { delete() }
                }
            }
        }
        .padding(.leading, 52)
        .padding(.trailing, 12)
        .padding(.bottom, 12)
    }

    private var protocolLine: String {
        guard let flow = server.flow, !flow.isEmpty else { return server.protocolDisplay }
        return "\(server.protocolDisplay) · \(VGFormatters.formatProtocol(flow))"
    }

    private func detail(_ label: String, _ value: String, copy: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(SakugaTheme.dim)
            HStack(spacing: 6) {
                Text(value)
                    .font(VGTokens.Typography.monoCaption.weight(.bold))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if copy {
                    Button { actions.copyAddress() } label: {
                        Image(systemName: "doc.on.doc").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SakugaTheme.dim)
                    .accessibilityLabel(L("Копировать адрес"))
                }
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        let hasAny = server.orphaned || server.isUnencryptedProxy || server.vlessEncryption || server.tlsPinned || server.tlsInsecureIgnored
            || (server.antiDpi.map { $0.tlsFragment != nil || $0.udpNoise != nil } ?? false)
        if hasAny {
            HStack(spacing: 6) {
                if server.orphaned {
                    VGStatusBadge(L("Нет в подписке"), tone: .warning)
                        .help(L("Сервер пропал из подписки, но оставлен, потому что он активен или служит входным релеем. Если он вернётся в подписку, отметка снимется; если перестанет использоваться, следующее обновление его удалит."))
                }
                if server.isUnencryptedProxy {
                    VGStatusBadge(L("Без шифрования"), tone: .warning)
                        .help(server.protocol.lowercased() == "http"
                            ? L("Трафик до HTTP-прокси не шифруется и не поддерживает UDP. Безопасно как exit-узел за VLESS/Trojan (2-hop).")
                            : L("Трафик до SOCKS5-прокси не шифруется. Безопасно как exit-узел за VLESS/Trojan (2-hop)."))
                }
                if let anti = server.antiDpi, anti.tlsFragment != nil || anti.udpNoise != nil {
                    VGStatusBadge("DPI", tone: .accent)
                        .help(anti.tlsFragment != nil ? L("Включена фрагментация TLS ClientHello") : L("Включены UDP-шумовые пакеты"))
                }
                if server.vlessEncryption {
                    VGStatusBadge("PQ", tone: .accent)
                        .help(L("Включено постквантовое шифрование VLESS (encryption)"))
                }
                if server.tlsPinned {
                    VGStatusBadge(L("Пин TLS"), tone: .neutral)
                        .help(L("Сертификат сервера закреплён по SHA-256: подключение возможно только к серверу с этим сертификатом"))
                } else if server.tlsInsecureIgnored {
                    VGStatusBadge("insecure", tone: .warning)
                        .help(L("Ссылка просила отключить проверку TLS-сертификата. Xray 26 так больше не умеет, поэтому сертификат проверяется. Если у сервера самоподписанный сертификат, подключиться не получится — попросите у провайдера ссылку с пином (pcs=…)."))
                }
            }
        }
    }
}

/// Four signal bars for an end-to-end URL-test latency (TCP + tunnel + TLS + HTTP 204).
struct PingBars: View {
    let ms: Int

    private var level: Int { ms < 250 ? 4 : (ms < 500 ? 3 : (ms < 1000 ? 2 : 1)) }
    private var tint: Color {
        ms < 500 ? VGTokens.Colors.statusProtected : (ms < 1000 ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(i < level ? tint : SakugaTheme.divider)
                    .frame(width: 4, height: CGFloat(5 + i * 3))
            }
        }
        .frame(height: 14, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

/// Details and group bodies unfold from the top edge like cloth (cape-whip).
struct UnfurlModifier: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 1, y: 0.55 + 0.45 * progress, anchor: .top)
            .rotation3DEffect(.degrees(Double(1 - progress) * -16), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.5)
            .opacity(Double(progress))
    }
}

// MARK: - Group card

/// A collapsible, reorderable group of servers («Свои серверы» or one subscription). Opening plays the
/// sakuga-vfx accordion beats: a pink spin-arc cracks the seam («シュッ!»), the body whips open like a
/// cape («バサッ!») and sparkles land; closing snaps shut («パチン!»).
struct ServerGroupCard<Summary: View, Content: View>: View {
    let title: String
    let count: Int
    let isCollapsed: Bool
    let isLifted: Bool
    let onToggle: () -> Void
    let gripGesture: AnyGesture<Void>
    let onMove: (Int) -> Void
    @ViewBuilder let summary: () -> Summary
    @ViewBuilder let content: () -> Content

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var cracking = false
    @State private var whip = false
    @State private var word: String?
    @State private var stageRect: CGRect = .zero
    @FocusState private var gripFocused: Bool

    private var calm: Bool { quietMode || reduceMotion }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !isCollapsed {
                VStack(alignment: .leading, spacing: 8) {
                    content()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(calm ? .opacity : .asymmetric(
                    insertion: .modifier(active: UnfurlModifier(progress: 0), identity: UnfurlModifier(progress: 1)),
                    removal: .modifier(active: UnfurlModifier(progress: 0.2), identity: UnfurlModifier(progress: 1)).animation(.easeIn(duration: 0.16))
                ))
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.background.opacity(0.55)))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isLifted ? SakugaTheme.effectLine : SakugaTheme.divider, lineWidth: isLifted ? 2 : 1.5)
        )
        .overlay {
            if isLifted && !calm {
                LockBrackets()
                    .stroke(SakugaTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .padding(-6)
            }
        }
        .overlay(alignment: .top) {
            if let word {
                Text(word)
                    .font(.system(size: 22, weight: .black, design: .rounded))
                    .foregroundStyle(SakugaTheme.accent)
                    .shadow(color: SakugaTheme.background, radius: 0, x: 1.5, y: 1.5)
                    .rotationEffect(.degrees(-8))
                    .offset(y: -22)
                    .transition(.scale(scale: 2.2).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .rotation3DEffect(.degrees(whip ? -10 : 0), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.5)
        .sakugaStageFrame($stageRect)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(gripFocused ? SakugaTheme.accentText : SakugaTheme.dim)
                .frame(width: 26, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).strokeBorder(gripFocused ? SakugaTheme.accent : SakugaTheme.divider.opacity(0.6), lineWidth: 1.5))
                .contentShape(Rectangle())
                .gesture(gripGesture)
                .focusable()
                .focused($gripFocused)
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { onMove(-1); return .handled }
                .onKeyPress(.downArrow) { onMove(1); return .handled }
                .help(L("Перетащите или используйте ↑ ↓"))
                .accessibilityLabel(L("Переместить группу %@", title))
                .accessibilityAction(named: L("Выше")) { onMove(-1) }
                .accessibilityAction(named: L("Ниже")) { onMove(1) }

            Button(action: toggle) {
                HStack(spacing: 10) {
                    ZStack {
                        if cracking {
                            SpinArc()
                                .stroke(SakugaTheme.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                                .frame(width: 30, height: 30)
                                .transition(.scale.combined(with: .opacity))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .heavy))
                            .foregroundStyle(cracking ? SakugaTheme.accentText : SakugaTheme.dim)
                            .rotationEffect(.degrees(isCollapsed ? (cracking ? 0 : -90) : 0))
                            .scaleEffect(cracking ? 1.3 : 1)
                    }
                    .frame(width: 22)
                    Text(title)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(SakugaTheme.ink)
                        .lineLimit(1)
                    Text("\(count)")
                        .font(.system(size: 12, weight: .heavy, design: .rounded))
                        .foregroundStyle(SakugaTheme.dim)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(SakugaTheme.divider, lineWidth: 1.5))
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isCollapsed ? L("свёрнуто") : L("развёрнуто"))

            summary()
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 50)
    }

    private func toggle() {
        let opening = isCollapsed
        guard !calm else {
            withAnimation(.easeInOut(duration: 0.18)) { onToggle() }
            return
        }
        if opening {
            withAnimation(.spring(response: 0.12, dampingFraction: 0.5)) {
                cracking = true
                word = "シュッ!"
            }
            fx?.lines(x: Double(stageRect.minX) + 60, y: Double(stageRect.minY) + 25, n: 4, dir: .pi, len: 60, spread: 8, life: 0.16)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.105) {
                whip = true
                withAnimation(.spring(response: 0.34, dampingFraction: 0.62)) {
                    cracking = false
                    onToggle()
                    whip = false
                }
                withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) { word = "バサッ!" }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                withAnimation(.easeOut(duration: 0.2)) { word = nil }
                fx?.kira(x: Double(stageRect.minX) + 4, y: Double(stageRect.minY) + 4, r: 12, life: 0.7)
                fx?.kira(x: Double(stageRect.maxX) - 8, y: Double(stageRect.maxY) - 8, r: 14, life: 0.8)
            }
        } else {
            withAnimation(.spring(response: 0.14, dampingFraction: 0.5)) { word = "パチン!" }
            withAnimation(.easeIn(duration: 0.18)) { onToggle() }
            fx?.donut(x: Double(stageRect.midX), y: Double(stageRect.minY) + 30, r: 20, vx: 0, vy: -12, life: 0.6)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                withAnimation(.easeOut(duration: 0.2)) { word = nil }
            }
        }
    }
}

/// 280° spin arrow around the chevron while a group cracks open.
private struct SpinArc: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2, startAngle: .degrees(-70), endAngle: .degrees(210), clockwise: false)
        return p
    }
}

/// Pink corner "lock" brackets around a lifted group.
struct LockBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        let l: CGFloat = 16
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l)); p.addLine(to: CGPoint(x: rect.minX, y: rect.minY)); p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))
        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - l)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        p.move(to: CGPoint(x: rect.minX + l, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        return p
    }
}
