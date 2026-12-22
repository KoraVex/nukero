import SwiftUI
import NukeroSchema

/// «История трафика»: what passed through Nukero by day and by server. Byte counts only — no sites.
struct TrafficHistoryCard: View {
    let history: TrafficHistory
    let servers: [ServerProfile]
    var revision: UInt64? = nil

    enum Period: Int, CaseIterable, Identifiable {
        case week = 7
        case month = 30

        var id: Int { rawValue }
        var title: String { self == .week ? L("7 дней") : L("30 дней") }
    }

    @AppStorage("trafficHistoryPeriod") private var periodRaw: Int = Period.week.rawValue
    @AppStorage(TrafficHistoryRecorder.enabledKey) private var enabled: Bool = true
    @State private var hoveredDay: Date?
    @State private var memo = Memo()

    private final class Memo {
        var history: TrafficHistory?
        var revision: UInt64?
        var periodRaw: Int = -1
        var computedAt: Date?
        var snapshot: TrafficHistory.Snapshot?
        var serverSignature: [(String, String)] = []
        var serverNamesById: [String: String] = [:]

        func snapshot(for history: TrafficHistory, revision: UInt64?, periodRaw: Int, now: Date) -> TrafficHistory.Snapshot {
            if let cached = snapshot,
               self.periodRaw == periodRaw,
               let computedAt,
               Calendar.current.isDate(now, inSameDayAs: computedAt) {
                if let revision, self.revision == revision {
                    return cached
                }
                if revision == nil, self.history == history {
                    return cached
                }
            }
            let days = Period(rawValue: periodRaw)?.rawValue ?? Period.week.rawValue
            let next = history.snapshot(days: days, now: now)
            self.revision = revision
            self.history = revision == nil ? history : nil
            self.periodRaw = periodRaw
            self.computedAt = now
            self.snapshot = next
            return next
        }

        func serverNames(for servers: [ServerProfile]) -> [String: String] {
            if serverSignature.count == servers.count &&
               zip(serverSignature, servers).allSatisfy({ $0.0 == $1.id && $0.1 == $1.name }) {
                return serverNamesById
            }
            serverSignature = servers.map { ($0.id, $0.name) }
            serverNamesById = Dictionary(servers.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            return serverNamesById
        }
    }

    private var period: Period { Period(rawValue: periodRaw) ?? .week }

    var body: some View {
        let snap = memo.snapshot(for: history, revision: revision, periodRaw: periodRaw, now: Date())
        let serverNames = memo.serverNames(for: servers)
        let series = snap.series
        let summary = snap.summary
        let shares = snap.shares

        VGCard(padding: VGTokens.Spacing.cardPaddingCompact) {
            VStack(alignment: .leading, spacing: 12) {
                VGSectionHeader(
                    L("История трафика"),
                    subtitle: enabled
                        ? L("Сколько данных прошло по дням и через какие серверы. Посещённые сайты не сохраняются")
                        : L("Запись выключена в «Настройки → Данные»")
                ) {
                    SakugaTabs(
                        items: Period.allCases.map { SakugaTabItem(id: $0.rawValue, title: $0.title) },
                        selection: $periodRaw,
                        compact: true
                    )
                    .fixedSize()
                    .onChange(of: periodRaw) { _, _ in hoveredDay = nil }
                }

                if summary.total == 0 {
                    Text(enabled
                         ? L("Пока пусто: данные появятся, пока защита включена")
                         : L("За этот период ничего не записано"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    totals(summary)
                    bars(series)
                    if !shares.isEmpty { serverList(shares, tunnelTotal: summary.tunnel, serverNames: serverNames) }
                }
            }
        }
    }

    // MARK: - Parts

    private func totals(_ summary: TrafficHistory.Summary) -> some View {
        HStack(spacing: 18) {
            figure(L("Всего"), VGFormatters.formatBytes(summary.total),
                   detail: "↓ \(VGFormatters.formatBytes(summary.download))  ↑ \(VGFormatters.formatBytes(summary.upload))")
            figure(L("Через VPN"), VGFormatters.formatBytes(summary.tunnel), tint: VGTokens.Colors.accentPrimary)
            figure(L("Напрямую"), VGFormatters.formatBytes(summary.direct), tint: VGTokens.Colors.textTertiary)
            Spacer(minLength: 0)
        }
    }

    private func figure(_ title: String, _ value: String, detail: String? = nil, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if let tint {
                    Circle().fill(tint).frame(width: 7, height: 7).accessibilityHidden(true)
                }
                Text(title)
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            Text(value)
                .font(VGTokens.Typography.metricCompact)
                .monospacedDigit()
                .foregroundStyle(VGTokens.Colors.textPrimary)
            if let detail {
                Text(detail)
                    .font(VGTokens.Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func bars(_ series: [TrafficHistory.DayPoint]) -> some View {
        let peak = max(1, series.map(\.total).max() ?? 1)
        let height: CGFloat = 72
        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
            HStack(alignment: .bottom, spacing: period == .week ? 8 : 3) {
                ForEach(series) { point in
                    let tunnelH = height * CGFloat(Double(point.tunnel) / Double(peak))
                    let directH = height * CGFloat(Double(point.direct) / Double(peak))
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        if point.direct > 0 {
                            UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
                                .fill(VGTokens.Colors.textTertiary.opacity(0.55))
                                .frame(height: max(1, directH))
                        }
                        Rectangle()
                            .fill(VGTokens.Colors.accentPrimary.opacity(hoveredDay == nil || hoveredDay == point.date ? 1 : 0.45))
                            .frame(height: point.total == 0 ? 1 : max(point.tunnel > 0 ? 1 : 0, tunnelH))
                    }
                    .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                    .accessibilityElement()
                    .accessibilityLabel(dayHelp(point))
                }
            }
            .contentShape(Rectangle())
            // One hover tracker for the whole strip: per-bar `onHover` can miss the exit and leave a day stuck.
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let slot = geo.size.width / CGFloat(max(1, series.count))
                    let index = min(series.count - 1, max(0, Int(location.x / max(1, slot))))
                    let nextDay = series.isEmpty ? nil : series[index].date
                    if hoveredDay != nextDay {
                        hoveredDay = nextDay
                    }
                case .ended:
                    if hoveredDay != nil {
                        hoveredDay = nil
                    }
                }
            }
            }
            .frame(height: height)
            HStack {
                Text(series.first.map { Self.dayFormatter.string(from: $0.date) } ?? "")
                Spacer()
                Text(hoveredPoint(series).map(dayHelp) ?? L("Сегодня"))
            }
            .font(VGTokens.Typography.caption)
            .monospacedDigit()
            .foregroundStyle(VGTokens.Colors.textSecondary)
        }
    }

    private func serverList(_ shares: [TrafficHistory.ServerShare], tunnelTotal: Int64, serverNames: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Через серверы"))
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            ForEach(shares.prefix(6)) { share in
                HStack(spacing: 8) {
                    Text(serverName(share.serverId, serverNames: serverNames))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    GeometryReader { geo in
                        Capsule()
                            .fill(VGTokens.Colors.accentPrimary.opacity(0.8))
                            .frame(width: max(2, geo.size.width * CGFloat(Double(share.bytes) / Double(max(1, tunnelTotal)))))
                    }
                    .frame(width: 90, height: 5)
                    Text(VGFormatters.formatBytes(share.bytes))
                        .font(VGTokens.Typography.caption)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .frame(minWidth: 64, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: - Helpers

    private func serverName(_ id: String, serverNames: [String: String]) -> String {
        if id == TrafficHistory.unknownServer { return L("Сервер не определён") }
        return serverNames[id] ?? L("Удалённый сервер")
    }

    private func hoveredPoint(_ series: [TrafficHistory.DayPoint]) -> TrafficHistory.DayPoint? {
        guard let hoveredDay else { return nil }
        return series.first { $0.date == hoveredDay }
    }

    private func dayHelp(_ point: TrafficHistory.DayPoint) -> String {
        L("%@: через VPN %@, напрямую %@",
          Self.dayFormatter.string(from: point.date),
          VGFormatters.formatBytes(point.tunnel),
          VGFormatters.formatBytes(point.direct))
    }

    @MainActor
    private static var cachedDayFormatter: (localeId: String, formatter: DateFormatter)?

    @MainActor
    private static var dayFormatter: DateFormatter {
        let locale = L10n.locale
        if let cached = cachedDayFormatter, cached.localeId == locale.identifier {
            return cached.formatter
        }
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("dMMM")
        cachedDayFormatter = (locale.identifier, f)
        return f
    }
}
