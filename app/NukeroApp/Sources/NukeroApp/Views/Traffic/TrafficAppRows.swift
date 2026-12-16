import SwiftUI
import AppKit

/// Where a ⋯ button sits: in the page (to place the menu) and on the FX stage (for effects).
struct TrafficMenuAnchor: Equatable {
    var page: CGRect
    var stage: CGRect
}

/// The ⋯ button of a row. Reports its own frame on tap, so rows need no geometry tracking while scrolling.
struct TrafficMoreButton: View {
    let label: String
    let onTap: (TrafficMenuAnchor) -> Void

    var body: some View {
        GeometryReader { geo in
            Button {
                onTap(TrafficMenuAnchor(page: geo.frame(in: .named(TrafficMonitorView.pageSpace)),
                                        stage: geo.frame(in: .named("sakugaStage"))))
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(SakugaTheme.ink)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VGIconButtonStyle())
            .help(label)
            .accessibilityLabel(label)
        }
        .frame(width: 28, height: 28)
    }
}

struct TrafficRouteBadge: View {
    let kind: TrafficRouteKind

    private var title: String {
        switch kind {
        case .proxy: return L("Туннель")
        case .direct: return L("Напрямую")
        case .mixed: return L("Смешанно")
        }
    }

    private var tint: Color {
        switch kind {
        case .proxy: return RuleModeSwitch.tint(.proxy)
        case .direct: return RuleModeSwitch.tint(.direct)
        case .mixed: return SakugaTheme.effectLine
        }
    }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(tint.opacity(0.45), lineWidth: 1))
            .help(kind == .mixed ? L("Часть сайтов идёт через туннель, часть — напрямую") : title)
    }
}

/// The last half-minute of download speed.
struct TrafficSparkline: View {
    let samples: [Int64]
    let tint: Color

    var body: some View {
        Canvas { ctx, size in
            guard samples.count > 1 else {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: size.height - 1))
                line.addLine(to: CGPoint(x: size.width, y: size.height - 1))
                ctx.stroke(line, with: .color(tint.opacity(0.35)), lineWidth: 1.5)
                return
            }
            let peak = Double(max(samples.max() ?? 1, 1))
            let step = size.width / CGFloat(TrafficRateTracker.historyLength - 1)
            let start = size.width - step * CGFloat(samples.count - 1)
            var line = Path()
            for (i, value) in samples.enumerated() {
                let point = CGPoint(x: start + step * CGFloat(i),
                                    y: size.height - 1 - CGFloat(Double(value) / peak) * (size.height - 3))
                i == 0 ? line.move(to: point) : line.addLine(to: point)
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: start, y: size.height))
            area.closeSubpath()
            ctx.fill(area, with: .color(tint.opacity(0.14)))
            ctx.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

struct TrafficProcessIconView: View {
    let path: String?
    let isSystem: Bool

    var body: some View {
        if let path, let appRange = path.range(of: ".app"),
           let icon = AppIconCache.shared.icon(forAppPath: String(path[..<appRange.upperBound])) {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: isSystem ? "gearshape.2.fill" : "app.dashed")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SakugaTheme.dim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

struct TrafficAppRow: View {
    let group: AppTrafficGroup
    let rate: TrafficRateTracker.Rate?
    let history: [Int64]
    let isExpanded: Bool
    let onToggle: () -> Void
    let onMenu: (TrafficMenuAnchor) -> Void

    private var subtitle: String {
        let counts = L("сайтов: %@ · соединений: %@", "\(group.sites.count)", "\(group.connectionCount)")
        return group.note.map { "\($0) · \(counts)" } ?? counts
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(SakugaTheme.dim)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    TrafficProcessIconView(path: group.processPath, isSystem: group.isSystem)
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(SakugaTheme.ink)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SakugaTheme.dim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    TrafficSparkline(samples: history, tint: group.route == .direct ? RuleModeSwitch.tint(.direct) : SakugaTheme.accent)
                        .frame(width: 120, height: 24)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("↓ " + VGFormatters.formatSpeed(rate?.down ?? 0))
                            .foregroundStyle(SakugaTheme.accentText)
                        Text("↑ " + VGFormatters.formatSpeed(rate?.up ?? 0))
                            .foregroundStyle(SakugaTheme.effectLine)
                    }
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: 96, alignment: .trailing)
                    TrafficRouteBadge(kind: group.route)
                        .frame(width: 92, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(group.processPath ?? group.name)
            .accessibilityLabel("\(group.name), \(subtitle)")
            .accessibilityValue(isExpanded ? L("развёрнуто") : L("свёрнуто"))
            .accessibilityHint(L("Показать сайты программы"))

            TrafficMoreButton(label: L("Действия для %@", group.name), onTap: onMenu)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .vgHoverRow(cornerRadius: 0)
    }
}

struct TrafficSiteRow: View {
    let group: AppTrafficGroup
    let site: GroupedTrafficEntry
    let reason: TrafficRouteReason
    let showIPs: Bool
    let isExplained: Bool
    let serverName: String?
    let onMenu: (TrafficMenuAnchor) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text(site.destinationHost)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(SakugaTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if showIPs, let ip = site.destinationIp, ip != site.destinationHost {
                        Text(ip)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SakugaTheme.dim)
                            .lineLimit(1)
                    }
                    if site.connectionCount > 1 {
                        Text("×\(site.connectionCount)")
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(SakugaTheme.dim)
                    }
                }
                .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                .help(site.destinationHost)

                Text(reason.text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SakugaTheme.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 230, alignment: .leading)
                    .help(reason.text)

                VStack(alignment: .trailing, spacing: 1) {
                    Text("↓ " + VGFormatters.formatBytes(site.totalDownload))
                    Text("↑ " + VGFormatters.formatBytes(site.totalUpload))
                }
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(SakugaTheme.dim)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 96, alignment: .trailing)

                TrafficRouteBadge(kind: site.isProxy ? .proxy : .direct)
                    .frame(width: 92, alignment: .leading)

                TrafficMoreButton(label: L("Действия для %@", site.destinationHost), onTap: onMenu)
            }
            .padding(.leading, 62)
            .padding(.trailing, 12)
            .padding(.vertical, 6)

            if isExplained {
                explanation
                    .padding(.leading, 62)
                    .padding(.trailing, 140)
                    .padding(.bottom, 8)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .vgHoverRow(cornerRadius: 0)
        .accessibilityElement(children: .contain)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 4) {
            step(1, L("Программа %@ открыла %@", group.name, site.destinationHost))
            step(2, L("Сработало: %@", reason.text))
            step(3, site.isProxy
                 ? L("Путь: через туннель (%@)", serverName ?? L("ваш сервер"))
                 : L("Путь: напрямую, с вашего обычного IP"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SakugaTheme.surface2.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)")
                .font(.system(size: 11, weight: .black, design: .rounded))
                .foregroundStyle(SakugaTheme.card)
                .frame(width: 16, height: 16)
                .background(Circle().fill(SakugaTheme.dim))
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SakugaTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
