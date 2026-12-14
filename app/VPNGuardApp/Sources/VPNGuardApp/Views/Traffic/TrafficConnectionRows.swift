import SwiftUI

struct TrafficGroupedConnectionRow: View {
    @Bindable var vm: VPNGuardViewModel
    let entry: GroupedTrafficEntry
    let onInspect: (ClashConnection) -> Void
    let onCloseGroup: ([String]) -> Void

    var body: some View {
        let hasDomain = VPNGuardViewModel.isValidDomainHost(entry.destinationHost)
        let hasPath = !(entry.processPath ?? "").isEmpty

        HStack(spacing: 12) {
            HStack(spacing: 10) {
                TrafficProcessIconView(path: entry.processPath, isProxy: entry.isProxy)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(entry.processName)
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                            .lineLimit(1)

                        if entry.connectionCount > 1 {
                            Text("×\(entry.connectionCount)")
                                .font(VGTokens.Typography.badge.monospaced())
                                .monospacedDigit()
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .padding(.horizontal, VGPrimitives.Space.s4)
                                .padding(.vertical, 1)
                                .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.mini, style: .continuous))
                        }
                    }

                    if let subtitle = shortProcessSubtitle(entry.processPath) {
                        Text(subtitle)
                            .font(VGTokens.Typography.micro)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(width: 175, alignment: .leading)
            .help(entry.processPath ?? entry.processName)

            Divider().frame(height: 24).opacity(0.45)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.destinationHost)
                    .font(VGTokens.Typography.monoCaptionEmphasis)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let ip = entry.destinationIp, ip != entry.destinationHost {
                    Text(ip)
                        .font(VGTokens.Typography.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down")
                        .font(VGTokens.Typography.micro)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                    Text(VGFormatters.formatBytes(entry.totalDownload))
                        .font(VGTokens.Typography.monoCaptionEmphasis)
                        .monospacedDigit()
                }
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(VGTokens.Typography.micro)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .accessibilityHidden(true)
                    Text(VGFormatters.formatBytes(entry.totalUpload))
                        .font(VGTokens.Typography.monoCaptionEmphasis)
                        .monospacedDigit()
                }
            }
            .frame(width: 82, alignment: .trailing)

            TrafficRouteSwitcherControl(
                vm: vm,
                host: entry.destinationHost,
                processPath: entry.processPath,
                isProxy: entry.isProxy,
                hasDomain: hasDomain,
                hasPath: hasPath
            )

            Button {
                onInspect(entry.sampleConnection)
            } label: {
                Image(systemName: "info.circle")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle())
            .help(L("Инспектор маршрута (Explain)"))
            .accessibilityLabel(L("Инспектор маршрута для %@", "\(entry.processName)"))

            Button {
                onCloseGroup(entry.connectionIds)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle(isDestructive: true))
            .help(L("Разорвать все соединения этой группы"))
            .accessibilityLabel(L("Разорвать все соединения %@ к %@", "\(entry.processName)", "\(entry.destinationHost)"))
        }
        .padding(.horizontal, VGComponentTokens.Row.horizontalPadding)
        .padding(.vertical, VGComponentTokens.Row.verticalPadding)
        .vgHoverRow(cornerRadius: 0)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: L("Открыть инспектор маршрута")) {
            onInspect(entry.sampleConnection)
        }
        .contextMenu {
            Button(L("Инспектор маршрута (Explain)")) {
                onInspect(entry.sampleConnection)
            }
            Divider()
            TrafficRuleContextMenuItems(vm: vm, host: entry.destinationHost, processPath: entry.processPath)
        }
    }
}

struct TrafficSingleConnectionRow: View {
    @Bindable var vm: VPNGuardViewModel
    let conn: ClashConnection
    let onInspect: (ClashConnection) -> Void
    let onClose: (ClashConnection) -> Void

    var body: some View {
        let hasDomain = VPNGuardViewModel.isValidDomainHost(conn.destinationHost)
        let hasPath = !(conn.metadata.processPath ?? "").isEmpty

        HStack(spacing: 12) {
            HStack(spacing: 10) {
                TrafficProcessIconView(path: conn.metadata.processPath, isProxy: conn.isProxy)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(conn.processName)
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)

                    if let subtitle = shortProcessSubtitle(conn.metadata.processPath) {
                        Text(subtitle)
                            .font(VGTokens.Typography.micro)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(width: 175, alignment: .leading)
            .help(conn.metadata.processPath ?? conn.processName)

            Divider().frame(height: 24).opacity(0.45)

            VStack(alignment: .leading, spacing: 2) {
                Text(conn.destinationDisplay)
                    .font(VGTokens.Typography.monoCaptionEmphasis)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 6) {
                    Text((conn.metadata.network ?? "TCP").uppercased())
                        .font(VGTokens.Typography.badge)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .padding(.horizontal, VGPrimitives.Space.s4)
                        .padding(.vertical, 1)
                        .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.mini, style: .continuous))

                    if let ip = conn.metadata.destinationIP, ip != conn.metadata.host {
                        Text(ip)
                            .font(VGTokens.Typography.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down")
                        .font(VGTokens.Typography.micro)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                    Text(conn.formattedDownload)
                        .font(VGTokens.Typography.monoCaptionEmphasis)
                        .monospacedDigit()
                }
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(VGTokens.Typography.micro)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .accessibilityHidden(true)
                    Text(conn.formattedUpload)
                        .font(VGTokens.Typography.monoCaptionEmphasis)
                        .monospacedDigit()
                }
            }
            .frame(width: 82, alignment: .trailing)

            TrafficRouteSwitcherControl(
                vm: vm,
                host: conn.destinationHost,
                processPath: conn.metadata.processPath,
                isProxy: conn.isProxy,
                hasDomain: hasDomain,
                hasPath: hasPath
            )

            Text(conn.formattedDuration)
                .font(VGTokens.Typography.monoCaption)
                .monospacedDigit()
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .frame(width: 48, alignment: .trailing)

            Button {
                onInspect(conn)
            } label: {
                Image(systemName: "info.circle")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle())
            .help(L("Инспектор маршрута (Explain)"))
            .accessibilityLabel(L("Инспектор маршрута для %@", "\(conn.processName)"))

            Button {
                onClose(conn)
            } label: {
                Image(systemName: "xmark.circle")
                    .font(VGTokens.Typography.body)
            }
            .buttonStyle(VGIconButtonStyle(isDestructive: true))
            .help(L("Разорвать это соединение"))
            .accessibilityLabel(L("Разорвать соединение %@ с %@", "\(conn.processName)", "\(conn.destinationDisplay)"))
        }
        .padding(.horizontal, VGComponentTokens.Row.horizontalPadding)
        .padding(.vertical, VGComponentTokens.Row.verticalPadding)
        .vgHoverRow(cornerRadius: 0)
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: L("Открыть инспектор маршрута")) {
            onInspect(conn)
        }
        .contextMenu {
            Button(L("Инспектор маршрута (Explain)")) {
                onInspect(conn)
            }
            Divider()
            TrafficRuleContextMenuItems(vm: vm, host: conn.destinationHost, processPath: conn.metadata.processPath)
            Divider()
            Button(L("Разорвать соединение"), role: .destructive) {
                onClose(conn)
            }
        }
    }
}

private func shortProcessSubtitle(_ path: String?) -> String? {
    guard let path, !path.isEmpty else { return nil }
    if let appRange = path.range(of: ".app") {
        let appPath = String(path[..<appRange.upperBound])
        return (appPath as NSString).lastPathComponent
    }
    return (path as NSString).deletingLastPathComponent
}
