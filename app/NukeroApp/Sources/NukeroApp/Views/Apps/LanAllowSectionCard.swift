import SwiftUI

public struct LanAllowSectionCard: View {
    @Bindable var vm: NukeroViewModel
    @State private var newIP: String = ""
    @State private var newLabel: String = ""
    @State private var isExpanded: Bool = false

    public init(vm: NukeroViewModel) {
        self.vm = vm
    }

    private var trimmedIP: String {
        newIP.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isIPValidOrEmpty: Bool {
        trimmedIP.isEmpty || LanAllowValidator.isValidRFC1918HostIP(trimmedIP)
    }

    private var canAddHost: Bool {
        !trimmedIP.isEmpty &&
        LanAllowValidator.isValidRFC1918HostIP(trimmedIP) &&
        !vm.lanAllowStatus.hosts.contains(where: { $0.ip == trimmedIP }) &&
        !vm.isApplyingLanAllow
    }

    private var canAddGateway: Bool {
        guard let gw = vm.lanAllowStatus.defaultGateway,
              LanAllowValidator.isValidRFC1918HostIP(gw) else {
            return false
        }
        return !vm.lanAllowStatus.hosts.contains(where: { $0.ip == gw }) && !vm.isApplyingLanAllow
    }

    public var body: some View {
        VGCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(VGTokens.Typography.sectionTitle)
                        .foregroundStyle(vm.lanAllowStatus.enabled ? VGTokens.Colors.statusProtected : VGTokens.Colors.textSecondary)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(L("Доступ песочницы к локальным устройствам"))
                                .font(VGTokens.Typography.cardTitle)
                                .foregroundStyle(VGTokens.Colors.textPrimary)

                            if vm.lanAllowStatus.enabled {
                                Text(L("LAN: %@ устр. • DNS :53/:853 блок", "\(vm.lanAllowStatus.hosts.count)"))
                                    .font(VGTokens.Typography.captionEmphasis)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(VGTokens.Colors.statusProtected.opacity(0.14))
                                    .foregroundStyle(VGTokens.Colors.statusProtected)
                                    .clipShape(Capsule())
                            }
                        }

                        Text(L("Точечный доступ из GID 888 к роутеру или ТВ-приставке (только RFC1918 IPv4, без DNS и выхода в WAN)"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    }

                    Spacer()

                    SakugaButton(
                        vm.isDiscoveringLanDevices ? L("Поиск...") : L("Найти в Wi-Fi"),
                        systemImage: vm.isDiscoveringLanDevices ? nil : "wifi.circle",
                        variant: .secondary,
                        impact: .light,
                        compact: true
                    ) {
                        withAnimation(.snappy(duration: 0.2)) {
                            isExpanded = true
                        }
                        Task { await vm.discoverLanDevices() }
                    }
                    .disabled(vm.isDiscoveringLanDevices)
                    .help(L("Найти устройства в текущей локальной Wi-Fi подсети"))

                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? L("Свернуть список устройств") : L("Настроить устройства"))
                    .help(isExpanded ? L("Свернуть список устройств") : L("Настроить устройства"))

                    SakugaCompactToggle(isOn: Binding(
                        get: { vm.lanAllowStatus.enabled },
                        set: { next in
                            if next { isExpanded = true }
                            Task { await vm.setLanAllowEnabled(next) }
                        }
                    ), label: L("Доступ песочницы к локальным устройствам"))
                    .disabled(vm.isApplyingLanAllow)
                }

                if isExpanded {
                    Divider().opacity(0.45)

                    HStack(spacing: 8) {
                        TextField(L("IPv4 (напр. 192.168.1.50)"), text: $newIP)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 185)
                            .onSubmit {
                                guard canAddHost else { return }
                                submitHost()
                            }

                        TextField(L("Метка (напр. ТВ-приставка)"), text: $newLabel)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                guard canAddHost else { return }
                                submitHost()
                            }

                        SakugaButton(L("Добавить"), systemImage: "plus", variant: .primary, impact: .medium, compact: true) {
                            submitHost()
                        }
                        .disabled(!canAddHost)

                        if canAddGateway, let gw = vm.lanAllowStatus.defaultGateway {
                            SakugaButton(L("Добавить роутер (%@)", "\(gw)"), variant: .secondary, impact: .light, compact: true) {
                                Task { await vm.addDefaultGatewayToLanAllow() }
                            }
                        }
                    }

                    if !isIPValidOrEmpty {
                        Text(L("Разрешены только одиночные RFC1918 IPv4 (10.x.x.x, 172.16–31.x.x, 192.168.x.x) без подсетей."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.statusDanger)
                    }

                    if vm.isDiscoveringLanDevices {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("Сканирование локальной подсети Wi-Fi..."))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                    } else if vm.hasDiscoveredLanDevices {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(L("Найденные устройства"))
                                    .font(VGTokens.Typography.captionEmphasis)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                                if let subnet = vm.discoveredLanSubnet {
                                    Text("(\(subnet))")
                                        .font(VGTokens.Typography.caption)
                                        .monospaced()
                                        .foregroundStyle(VGTokens.Colors.textSecondary)
                                }
                                Spacer()
                                Button(L("Скрыть")) {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        vm.clearDiscoveredLanDevices()
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                            }

                            if vm.discoveredLanDevices.isEmpty {
                                Text(L("Устройства в локальной подсети не найдены."))
                                    .font(VGTokens.Typography.caption)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                            } else {
                                ForEach(vm.discoveredLanDevices) { device in
                                    let isAlreadyAdded = vm.lanAllowStatus.hosts.contains(where: { $0.ip == device.ip })
                                    HStack(spacing: 10) {
                                        Text(device.ip)
                                            .font(VGTokens.Typography.body)
                                            .monospaced()
                                            .foregroundStyle(VGTokens.Colors.textPrimary)

                                        if !device.suggestedLabel.isEmpty {
                                            Text("· \(device.suggestedLabel)")
                                                .font(VGTokens.Typography.body)
                                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                                .lineLimit(1)
                                        }

                                        if !device.services.isEmpty {
                                            Text(device.services.joined(separator: ", "))
                                                .font(VGTokens.Typography.captionEmphasis)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(VGTokens.Colors.backgroundContent)
                                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                                .clipShape(Capsule())
                                        }

                                        Spacer()

                                        if isAlreadyAdded {
                                            Text(L("Добавлено"))
                                                .font(VGTokens.Typography.captionEmphasis)
                                                .foregroundStyle(VGTokens.Colors.statusProtected)
                                        } else {
                                            SakugaButton(L("Добавить"), systemImage: "plus", variant: .secondary, impact: .light, compact: true) {
                                                Task { await vm.addLanAllowHost(ip: device.ip, label: device.suggestedLabel) }
                                            }
                                            .disabled(vm.isApplyingLanAllow)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(VGTokens.Colors.backgroundContent.opacity(0.45))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                    }

                    if !vm.lanAllowStatus.enabled && !vm.lanAllowStatus.hosts.isEmpty {
                        Text(L("Доступ выключен: включите переключатель справа, чтобы разрешить выбранные устройства в песочнице."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                    }

                    if vm.lanAllowStatus.hosts.isEmpty {
                        Text(vm.lanAllowStatus.enabled
                             ? L("Список пуст: таблица PF очищена (действует Zero-LAN). Добавьте IP устройства.")
                             : L("Список устройств пуст."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                    } else {
                        if vm.hasDiscoveredLanDevices || vm.isDiscoveringLanDevices {
                            Divider().opacity(0.35)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("Разрешённые устройства (%@)", "\(vm.lanAllowStatus.hosts.count)"))
                                .font(VGTokens.Typography.captionEmphasis)
                                .foregroundStyle(VGTokens.Colors.textSecondary)

                            ForEach(vm.lanAllowStatus.hosts) { host in
                                HStack(spacing: 10) {
                                    Text(host.ip)
                                        .font(VGTokens.Typography.body)
                                        .monospaced()
                                        .foregroundStyle(VGTokens.Colors.textPrimary)

                                    if !host.label.isEmpty {
                                        Text("— \(host.label)")
                                            .font(VGTokens.Typography.body)
                                            .foregroundStyle(VGTokens.Colors.textSecondary)
                                    }

                                    Spacer()

                                    Button(role: .destructive) {
                                        Task { await vm.removeLanAllowHost(ip: host.ip) }
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(VGTokens.Colors.textSecondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(vm.isApplyingLanAllow)
                                    .help(L("Удалить %@", "\(host.ip)"))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(VGTokens.Colors.backgroundContent.opacity(0.6))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }

                    Text(L("Совет: ssh, adb и ping работают сразу; HTTP-клиентам (curl/fetch) в уже открытом терминале нужен перезапуск команды для обновления NO_PROXY."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }
        }
    }

    private func submitHost() {
        let ip = trimmedIP
        let label = newLabel
        Task {
            let added = await vm.addLanAllowHost(ip: ip, label: label)
            if added {
                newIP = ""
                newLabel = ""
            }
        }
    }
}
