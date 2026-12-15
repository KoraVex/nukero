import SwiftUI

struct TrafficConnectionInspectorSheet: View {
    var monitor: TrafficMonitorService
    let snapshot: ClashConnection
    var engine: UpstreamEngineKind = .xray
    let onDismiss: () -> Void

    var body: some View {
        let liveConn = monitor.connections.first(where: { $0.id == snapshot.id })
        let conn = liveConn ?? snapshot
        let isActive = (liveConn != nil)

        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                TrafficProcessIconView(path: conn.metadata.processPath, isProxy: conn.isProxy)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Инспектор маршрута (Live Runtime)"))
                        .font(VGTokens.Typography.sectionTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Text("\(conn.processName) → \(conn.destinationDisplay)")
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                VGStatusBadge(
                    isActive ? L("Активно") : L("Завершено"),
                    tone: isActive ? .protected : .neutral,
                    showDot: true
                )
            }

            Divider().opacity(0.45)

            VStack(alignment: .leading, spacing: 10) {
                inspectorStepRow(
                    step: L("1. Процесс / Хост"),
                    value: "\(conn.processName) · \(conn.destinationDisplay)",
                    detail: [conn.metadata.processPath, conn.metadata.destinationIP.map { "IP: \($0)" }, conn.metadata.network?.uppercased()]
                        .compactMap { $0 }
                        .joined(separator: " | ")
                )
                inspectorStepRow(
                    step: L("2. Сработавшее правило"),
                    value: conn.ruleDisplay,
                    detail: L("Вычислено sing-box в реальном времени (Clash API)")
                )
                inspectorStepRow(
                    step: "3. DNS",
                    value: conn.dnsDisplay,
                    detail: L("Режим DNS из метаданных соединения")
                )
                inspectorStepRow(
                    step: L("4. Маршрут / Выход"),
                    value: conn.chainsDisplay,
                    detail: conn.routeDetail(engine: engine)
                )
            }

            HStack {
                Spacer()
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 480)
        .background(SakugaTheme.background)
    }

    private func inspectorStepRow(step: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(step)
                .font(VGTokens.Typography.microEmphasis)
                .foregroundStyle(VGTokens.Colors.textSecondary)
            Text(value)
                .font(VGTokens.Typography.monoCaptionEmphasis)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .textSelection(.enabled)
            if !detail.isEmpty {
                Text(detail)
                    .font(VGTokens.Typography.micro)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
    }
}
