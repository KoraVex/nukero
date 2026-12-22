import SwiftUI

/// Active server: name, protocol and exit city, then the exit address with the connection check.
struct MenuBarServerCard: View {
    @Bindable var vm: NukeroViewModel
    let isExpanded: Bool
    let onToggleList: () -> Void
    let onOpenServers: () -> Void

    var body: some View {
        VStack(spacing: VGPrimitives.Space.s8) {
            serverButton
            if vm.isProtectionActive {
                Rectangle()
                    .fill(VGTokens.Colors.divider)
                    .frame(height: 1)
                MenuBarExitRow(vm: vm)
                    .id(vm.status.activeServerId ?? vm.activeServer?.id)
            }
        }
        .padding(VGPrimitives.Space.s10)
        .background(
            RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                .fill(VGTokens.Colors.surfaceLevel2)
        )
    }

    private var serverButton: some View {
        let canExpand = vm.servers.count > 1
        let name = vm.displayedActiveServerName ?? L("Сервер не выбран")
        let profile = vm.status.activeServerId.flatMap { id in vm.servers.first { $0.id == id } }
            ?? (vm.activeServer?.name == name ? vm.activeServer : nil)
        let place = vm.isProtectionActive
            ? NukeroViewModel.splitExitLocation(vm.status.exitLocation)?.place
            : nil
        let header = MenuBarServerHeader(name: name, protocolName: profile?.protocol, place: place)

        return Button(action: canExpand ? onToggleList : onOpenServers) {
            HStack(spacing: VGPrimitives.Space.s10) {
                Group {
                    if let flag = header.flag {
                        Text(flag).font(.title2)
                    } else {
                        Image(systemName: "globe")
                            .font(VGTokens.Typography.iconLarge)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }
                .frame(width: VGComponentTokens.Button.minIconHitTarget, alignment: .leading)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                    Text(header.title)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .minimumScaleFactor(0.85)
                    if let subtitle = header.subtitle {
                        Text(subtitle)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.tail)

                Spacer(minLength: VGPrimitives.Space.s4)

                if canExpand {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .font(VGTokens.Typography.iconSmall)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: VGPrimitives.Space.s32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([header.title, header.protocolLabel, vm.isProtectionActive ? vm.status.exitLocation : nil]
            .compactMap { $0 }.joined(separator: " · "))
        .accessibilityLabel(canExpand
            ? L("Сервер: %@. Нажмите, чтобы выбрать другой сервер", "\(name)")
            : L("Сервер: %@. Открыть настройки серверов", "\(name)"))
        .accessibilityValue(header.subtitle ?? "")
    }
}

/// Splits a server name into the parts the card shows on separate lines.
struct MenuBarServerHeader {
    let flag: String?
    let title: String
    let protocolLabel: String?
    let subtitle: String?

    init(name: String, protocolName: String?, place: String? = nil) {
        let label = protocolName.map(VGFormatters.formatProtocol) ?? ""
        let suffix = " (\(label))"
        let hasSuffix = !label.isEmpty && name.count > suffix.count && name.hasSuffix(suffix)
        let parts = ServerDisplayName.split(hasSuffix ? String(name.dropLast(suffix.count)) : name)
        flag = parts.flag
        title = parts.title
        // A custom name that already says the protocol is not repeated below it.
        protocolLabel = label.isEmpty || (!hasSuffix && name.localizedCaseInsensitiveContains(label)) ? nil : label
        let line = [protocolLabel, place.map(Self.city)].compactMap { $0 }.joined(separator: " · ")
        subtitle = line.isEmpty ? nil : line
    }

    /// "Frankfurt am Main, DE" → "Frankfurt am Main": the full place stays in the tooltip.
    private static func city(_ place: String) -> String {
        guard let comma = place.range(of: ", ", options: .backwards), comma.lowerBound > place.startIndex,
              place[comma.upperBound...].count == 2 else { return place }
        return String(place[..<comma.lowerBound])
    }
}

/// Exit address and «Проверить»: a `generate_204` round trip through the live tunnel
/// (`ConnectionCheck`). The result stays until the window closes or the check runs again.
private struct MenuBarExitRow: View {
    @Bindable var vm: NukeroViewModel
    @State private var isChecking = false
    @State private var outcome: ConnectionCheck.Outcome?

    var body: some View {
        VStack(alignment: .leading, spacing: VGPrimitives.Space.s4) {
            HStack(spacing: VGPrimitives.Space.s2) {
                exitAddress
                Spacer(minLength: VGPrimitives.Space.s4)
                if !vm.isPauseActive { checkButton }
            }
            // The row keeps its height with the IP, a lookup in progress or no answer.
            .frame(minHeight: VGComponentTokens.Button.minIconHitTarget)

            // Failure texts do not fit next to the address, so they get their own line.
            if let outcome, !outcome.isSuccess {
                Label(Self.describe(outcome), systemImage: "exclamationmark.triangle")
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.statusWarning)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .task(id: isChecking) {
            guard isChecking else { return }
            let result = await ConnectionCheck.run()
            guard !Task.isCancelled else { return }
            outcome = result
            isChecking = false
        }
        .onDisappear {
            isChecking = false
            outcome = nil
        }
    }

    @ViewBuilder private var exitAddress: some View {
        if let ip = vm.status.exitIp, !ip.isEmpty {
            Text(ip)
                .font(VGTokens.Typography.monoCaptionEmphasis)
                .monospacedDigit()
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(ip)
            VGCopyButton(ip, helpText: L("Скопировать выходной IP"))
        } else {
            HStack(spacing: VGPrimitives.Space.s4) {
                if vm.isExitIPResolutionPending {
                    SakugaCompactSpinner()
                        .accessibilityHidden(true)
                    Text(L("Определяем выходной IP…"))
                } else {
                    Text(L("Выходной IP не определён"))
                }
            }
            .font(VGTokens.Typography.caption)
            .foregroundStyle(VGTokens.Colors.textSecondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
        }
    }

    private var checkButton: some View {
        Button {
            outcome = nil
            isChecking = true
        } label: {
            HStack(spacing: VGPrimitives.Space.s6) {
                if isChecking {
                    SakugaCompactSpinner()
                    Text(L("Проверяем…"))
                } else if let outcome {
                    Image(systemName: outcome.isSuccess ? "checkmark.circle" : "arrow.clockwise")
                    Text(outcome.isSuccess ? Self.describe(outcome) : L("Повторить")).monospacedDigit()
                } else {
                    Image(systemName: "gauge.with.needle")
                    Text(L("Проверить"))
                }
            }
        }
        .buttonStyle(MenuBarOutlineButtonStyle(
            tint: outcome?.isSuccess == true ? VGTokens.Colors.statusProtected : VGTokens.Colors.textPrimary
        ))
        .disabled(isChecking)
        .fixedSize()
        .accessibilityLabel(L("Проверить соединение"))
        .accessibilityValue(isChecking ? L("Проверяем…") : outcome.map(Self.describe) ?? "")
        .help(L("Запрос через туннель к %@; задержка — второй запрос в том же соединении", PingPreferences.stored().target.title))
    }

    static func describe(_ outcome: ConnectionCheck.Outcome) -> String {
        switch outcome {
        case .ok(let ms): return L("%@ мс", "\(ms)")
        case .timeout: return L("Нет ответа")
        case .proxyUnreachable: return L("Туннель не отвечает")
        case .unexpectedStatus(let code): return L("Ответ %@ вместо 204", "\(code)")
        }
    }
}

/// Small ink-outlined button of the server card.
private struct MenuBarOutlineButtonStyle: ButtonStyle {
    let tint: Color
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
        configuration.label
            .font(VGTokens.Typography.captionStrong)
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, VGPrimitives.Space.s10)
            .frame(height: 26)
            .background(shape.fill(VGTokens.Colors.surfaceLevel1))
            .overlay(shape.fill(SakugaTheme.primary.opacity(configuration.isPressed ? 0.24 : (hovering ? 0.12 : 0))))
            .overlay(shape.strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: 1.5))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }
}
